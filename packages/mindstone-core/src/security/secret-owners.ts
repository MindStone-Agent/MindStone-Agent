/**
 * The stored secret ownership rule: a stored secret is used only by what stored it.
 *
 * A secret's owner is the one recorded when it was stored (`POST /admin/secrets/<name>` records it, in
 * `<dataDir>/admin/secret-owners.json`), else the one its name gives (secretOwnerFromName: the names the
 * Console's cards write), else none. A secret with no owner is used by nothing. The record wins over the name.
 *
 * Two checks apply the rule:
 * - by name, where a name is in hand (a registration, an MCP server's entry, the web search setting):
 *   storedSecretUseRefusal;
 * - by value, where only the copy a registration wrote is left (models.json, auth.json, a model listing's key):
 *   crossOwnerSecretCopy, which looks the value up among the stored secrets in memory. A copy is allowed when a
 *   secret the user owns holds the same value (a key entered again under its own name).
 * Neither ever puts a value in what it returns: only secret names.
 */

import { chmodSync, copyFileSync, existsSync, lstatSync, mkdirSync, readdirSync, readFileSync, realpathSync, renameSync, rmSync, statSync, writeFileSync } from "node:fs";
import { basename, dirname, join, resolve } from "node:path";
import { randomUUID } from "node:crypto";
import { ENTERPRISE_KINDS, sanitizeServiceAccountKey } from "../provider/enterprise.js";
import { credentialCandidates, literalProviderValues, type LiteralProviderValue } from "../provider/key-sources.js";
import { LOCAL_PROVIDER_PRESETS, isLocalProviderId, providerKeyEnvNames, providerKeyFix, readIsolatedModelsConfig } from "../provider/local-models.js";

/** Who owns, or uses, a stored secret. Enterprise endpoints are providers (`enterprise-azure`, ...). */
export type SecretOwner =
  | { kind: "provider"; id: string }
  | { kind: "mcp"; id: string }
  | { kind: "web-search" }
  | { kind: "connector"; id: string };

/** The rule, in the words every refusal and doctor line uses. */
export const STORED_SECRET_OWNER_RULE = "a stored secret is used only by what stored it, and sent only to the address it was entered for (the stored secret ownership rule)";

import { shownInMessage } from "./shown.js";

export { shownInMessage };

const OWNER_ID = /^[a-z0-9][a-z0-9-]{0,63}$/;

/** `provider:<id>`, `mcp:<id>`, `web-search` or `connector:<id>` as an owner, or undefined. */
export function parseSecretOwner(text: unknown): SecretOwner | undefined {
  if (typeof text !== "string") return undefined;
  if (text === "web-search") return { kind: "web-search" };
  const match = /^(provider|mcp|connector):(.+)$/.exec(text);
  if (!match || !OWNER_ID.test(match[2]!)) return undefined;
  return { kind: match[1] as "provider" | "mcp" | "connector", id: match[2]! };
}

/** The owner as parseSecretOwner reads it. */
export function secretOwnerText(owner: SecretOwner): string {
  return owner.kind === "web-search" ? "web-search" : `${owner.kind}:${owner.id}`;
}

/** The owner in a sentence: `provider openai`, `MCP server docs`, `the web search tool`, `connector telegram`. */
export function describeSecretOwner(owner: SecretOwner): string {
  if (owner.kind === "web-search") return "the web search tool";
  if (owner.kind === "mcp") return `MCP server ${owner.id}`;
  return `${owner.kind} ${owner.id}`;
}

export function sameSecretOwner(a: SecretOwner | undefined, b: SecretOwner | undefined): boolean {
  return a !== undefined && b !== undefined && secretOwnerText(a) === secretOwnerText(b);
}

/** The connector token names the Console's cards write (CONSOLE_TOKEN_FILES in the gateway; checked equal by smoke-stored-secret-owner-checks.mjs). */
export const CONNECTOR_SECRET_NAMES: Readonly<Record<string, string>> = Object.freeze({
  "telegram-bot.token": "telegram",
  "slack-bot.token": "slack",
  "slack-app.token": "slack",
  "discord-bot.token": "discord",
  "teams-app.secret": "teams",
});

const ENTERPRISE_FIELD = /^(enterprise-(?:azure|bedrock|vertex|openai))\.(secret|bearerTokenSecret|serviceAccountSecret|header-[a-z0-9-]{1,64})$/;

/**
 * The owner a secret's name gives, for the names the Console's cards write, or undefined:
 * - `provider-<id>.key`: provider `<id>` (a hosted provider's key);
 * - `enterprise-<kind>.<field>`: that enterprise endpoint (`secret`, `bearerTokenSecret`, `serviceAccountSecret`, `header-<name>`);
 * - `mcp-<server>.token`: that MCP server;
 * - `web-search-brave`: the web search tool;
 * - the connector token names (CONNECTOR_SECRET_NAMES): that connector;
 * - `<id>.key`: provider `<id>` (a local provider's or Ollama Cloud's key entered in setup).
 * Any other name (`<name>.secret`, a name stored before the allow-list) gives none.
 */
export function secretOwnerFromName(name: string): SecretOwner | undefined {
  const hosted = /^provider-([a-z0-9][a-z0-9-]{0,63})\.key$/.exec(name);
  if (hosted) return { kind: "provider", id: hosted[1]! };
  const enterprise = ENTERPRISE_FIELD.exec(name);
  if (enterprise) return { kind: "provider", id: enterprise[1]! };
  const mcp = /^mcp-([a-z0-9][a-z0-9-]{0,31})\.token$/.exec(name);
  if (mcp) return { kind: "mcp", id: mcp[1]! };
  if (name === "web-search-brave") return { kind: "web-search" };
  if (Object.hasOwn(CONNECTOR_SECRET_NAMES, name)) return { kind: "connector", id: CONNECTOR_SECRET_NAMES[name]! };
  const key = /^([a-z0-9][a-z0-9-]{0,63})\.key$/.exec(name);
  if (key) return { kind: "provider", id: key[1]! };
  return undefined;
}

const ENTERPRISE_KEY_FIELD: Readonly<Record<string, string>> = Object.freeze(
  Object.fromEntries(Object.values(ENTERPRISE_KINDS).map((info) => [info.providerId, info.fields.some((field) => field.name === "secret") ? "secret" : "bearerTokenSecret"])),
);

/** The name a user's own key is stored under when it is entered in its own setting. */
export function ownSecretName(user: SecretOwner): string {
  if (user.kind === "web-search") return "web-search-brave";
  if (user.kind === "mcp") return `mcp-${user.id}.token`;
  if (user.kind === "connector") return Object.entries(CONNECTOR_SECRET_NAMES).find(([, id]) => id === user.id)?.[0] ?? `${user.id}.secret`;
  if (Object.hasOwn(ENTERPRISE_KEY_FIELD, user.id)) return `${user.id}.${ENTERPRISE_KEY_FIELD[user.id]}`;
  if (Object.values(LOCAL_PROVIDER_PRESETS).some((preset) => preset.providerId === user.id)) return `${user.id}.key`;
  return `provider-${user.id}.key`;
}

/** What to do instead: a pinned provider registers again (providerKeyFix); anything else enters its key in its own setting. */
export function secretOwnerFix(user: SecretOwner): string {
  if (user.kind === "provider" && (isLocalProviderId(user.id) || providerKeyEnvNames(user.id) !== undefined)) return providerKeyFix(user.id);
  const own = ownSecretName(user);
  if (user.kind === "web-search") return `enter the Brave key again in the Console's settings (Web search and pages), which stores it as ${own}, or store it with POST /admin/secrets/${own}`;
  if (user.kind === "mcp") return `remove ${user.id} on the Console's MCP servers page and add it again with its token, which stores it as ${own}, or store it with POST /admin/secrets/${own} and save the server with POST /admin/mcp/servers/${user.id}`;
  if (user.kind === "connector") return connectorSecretFix(user.id, "tokenFile");
  const kind = Object.values(ENTERPRISE_KINDS).find((info) => info.providerId === user.id)?.kind;
  if (kind) return `enter the key again in the Enterprise endpoints form on the Console's Model providers page, which stores it as ${own} and registers ${user.id} again, or store it with POST /admin/secrets/${own} and call POST /admin/providers/enterprise/${kind}`;
  return `enter the key again under Hosted providers (API key) on the Console's Model providers page, which stores it as ${own} and sets it for ${user.id}, or store it with POST /admin/secrets/${own} and call POST /admin/auth/${user.id}`;
}

// ---------------------------------------------------------------- addresses

/** Brave Search's address: the web search key is sent only there (web-tools.ts). */
export const WEB_SEARCH_KEY_ADDRESS = "https://api.search.brave.com:443";

/**
 * The address a stored secret is bound to, from a URL: scheme, lower-case host (no trailing dot) and effective port.
 * A change of path or query on the same origin is the same address. Anything that isn't an http(s) URL is kept as
 * its lower-cased text (`default:<provider>`: a hosted provider at its built-in address). At most 300 characters.
 */
export function normalizeSecretAddress(raw: string): string {
  const text = raw.trim();
  try {
    const url = new URL(text);
    if (url.protocol === "http:" || url.protocol === "https:") {
      const host = url.hostname.toLowerCase().replace(/\.$/, "");
      const port = url.port || (url.protocol === "https:" ? "443" : "80");
      return `${url.protocol}//${host}:${port}`.slice(0, 300);
    }
  } catch {
    // Not a URL: kept as text.
  }
  return text.toLowerCase().slice(0, 300);
}

/**
 * The built-in providers whose API takes its address from settings rather than the baseUrl alone, as Pi's catalog
 * lists them (vendor/pi packages/ai/src/providers/data; smoke-stored-secret-owner-checks.mjs checks this against it).
 */
export const BUILT_IN_PROVIDER_APIS: Readonly<Record<string, string>> = Object.freeze({
  "amazon-bedrock": "bedrock-converse-stream",
  "azure-openai-responses": "azure-openai-responses",
  "google-vertex": "google-vertex",
});

/** A setting as Pi reads it (getProviderEnvValue): the provider's own env in auth.json, else the gateway's environment. */
function piSetting(env: Record<string, unknown> | undefined, name: string): string | undefined {
  const own = env?.[name];
  if (typeof own === "string" && own) return own.trim() || undefined;
  return process.env[name]?.trim() || undefined;
}

const BEDROCK_STANDARD_HOST = /^bedrock-runtime(?:-fips)?\.([a-z0-9-]+)\.amazonaws\.com(?:\.cn)?$/;

/**
 * Where one request of a model goes, as Pi resolves it for the model's API (vendor/pi packages/ai/src/api), normalized:
 * - `azure-openai-responses`: AZURE_OPENAI_BASE_URL, else `https://<AZURE_OPENAI_RESOURCE_NAME>.openai.azure.com`,
 *   else the baseUrl;
 * - `google-vertex`: the baseUrl unless it holds `{location}`; then Google's Vertex host, the global one with an API
 *   key (or with GOOGLE_CLOUD_LOCATION unset or `global`), `aiplatform.<us|eu>.rep.googleapis.com` for a
 *   multi-region, else `<location>-aiplatform.googleapis.com`;
 * - `bedrock-converse-stream`: the baseUrl when it isn't a standard Bedrock runtime host, or when it is one and no
 *   region is set; else the runtime host of the region (the model id's ARN, AWS_REGION or AWS_DEFAULT_REGION). With an
 *   AWS_PROFILE in the gateway's environment and no region, the AWS SDK takes the region from that profile, which the
 *   gateway can't read: `aws-profile-region:<provider>`, which no secret is bound to;
 * - any other API: the baseUrl.
 * A model with no baseUrl of its own or its provider's is at Pi's built-in address for the provider: `default:<id>`.
 */
export function requestAddress(providerId: string, api: unknown, baseUrl: unknown, env: Record<string, unknown> | undefined, apiKey?: unknown, modelId?: unknown): string {
  const base = typeof baseUrl === "string" && baseUrl.trim() ? baseUrl.trim() : undefined;
  const builtIn = normalizeSecretAddress(`default:${providerId}`);
  if (api === "azure-openai-responses") {
    const azure = piSetting(env, "AZURE_OPENAI_BASE_URL");
    if (azure) return normalizeSecretAddress(azure);
    const resource = piSetting(env, "AZURE_OPENAI_RESOURCE_NAME");
    if (resource) return normalizeSecretAddress(`https://${resource}.openai.azure.com/openai/v1`);
  } else if (api === "google-vertex") {
    if (base && !base.includes("{location}")) return normalizeSecretAddress(base);
    const key = typeof apiKey === "string" ? apiKey.trim() : "";
    const hasKey = key !== "" && key !== "gcp-vertex-credentials" && !/^<[^>]+>$/.test(key);
    const location = piSetting(env, "GOOGLE_CLOUD_LOCATION");
    if (hasKey || !location || location === "global") return normalizeSecretAddress("https://aiplatform.googleapis.com");
    if (location === "us" || location === "eu") return normalizeSecretAddress(`https://aiplatform.${location}.rep.googleapis.com`);
    return normalizeSecretAddress(`https://${location}-aiplatform.googleapis.com`);
  } else if (api === "bedrock-converse-stream") {
    let endpointRegion: string | undefined;
    try {
      endpointRegion = base ? BEDROCK_STANDARD_HOST.exec(new URL(base).hostname.toLowerCase())?.[1] : undefined;
    } catch {
      endpointRegion = undefined;
    }
    if (base && !endpointRegion) return normalizeSecretAddress(base);
    const configured = piSetting(env, "AWS_REGION") ?? piSetting(env, "AWS_DEFAULT_REGION");
    const ambientProfile = Boolean(process.env.AWS_PROFILE?.trim());
    const arnRegion = typeof modelId === "string" ? /^arn:aws(?:-[a-z0-9-]+)?:bedrock:([a-z0-9-]+):/.exec(modelId)?.[1] : undefined;
    if (!configured && !ambientProfile) return base ? normalizeSecretAddress(base) : builtIn;
    const region = arnRegion ?? configured;
    if (!region) return normalizeSecretAddress(`aws-profile-region:${providerId}`);
    return normalizeSecretAddress(`https://bedrock-runtime.${region}.amazonaws.com${region.startsWith("cn-") ? ".cn" : ""}`);
  }
  return base ? normalizeSecretAddress(base) : builtIn;
}

type ProviderEntryForAddress = { baseUrl?: unknown; api?: unknown; apiKey?: unknown; models?: Array<{ id?: unknown; baseUrl?: unknown; api?: unknown }> };

/**
 * Every address a provider in this Pi agent directory sends its key to, as Pi resolves each request: its built-in
 * models and the provider level (its baseUrl, which Pi gives its built-in models), each model listed in models.json
 * (a model's own baseUrl and api over the provider's), and, for an enterprise endpoint, where memory embedding sends
 * (enterpriseEmbeddingEndpoint: Azure's AZURE_OPENAI_BASE_URL from auth.json, else the provider's baseUrl). Sorted.
 */
export function providerSendAddresses(agentDir: string, providerId: string): string[] {
  return sendAddresses(agentDir, providerId, "pi");
}

/**
 * providerSendAddresses with the key read in either order: `"pi"` as Pi reads it (the provider's auth.json entry, then
 * models.json's apiKey), `"models-first"` as 0.3.14-beta read it (models.json's apiKey first), which only
 * rebindVertexUpgradeBindings uses, to recognize a binding the upgrade step made with that order.
 */
function sendAddresses(agentDir: string, providerId: string, keyOrder: "pi" | "models-first"): string[] {
  const provider = readIsolatedModelsConfig(agentDir).config.providers[providerId] as ProviderEntryForAddress | undefined;
  let credential: { key?: unknown; env?: Record<string, unknown> } | undefined;
  try {
    const path = join(agentDir, "auth.json");
    const data = existsSync(path) ? (JSON.parse(readFileSync(path, "utf-8")) as Record<string, { key?: unknown; env?: Record<string, unknown> }>) : {};
    credential = Object.hasOwn(data, providerId) ? data[providerId] : undefined;
  } catch {
    credential = undefined;
  }
  const env = credential?.env;
  // The key as Pi resolves it: a provider with an auth.json entry takes its key from there (none, if the entry has
  // none); models.json's apiKey is read only for a provider with no entry. For a Vertex service account registration
  // the gateway writes `configured-in-auth-json` to models.json (so the provider is valid for Pi) and
  // `<gcp-service-account>` to auth.json; read first, the models.json marker looked like an express-mode key and gave
  // Google's global host, while Pi sends to the location's own host (#717).
  const apiKey = keyOrder === "models-first" ? (provider?.apiKey ?? credential?.key) : credential ? credential.key : provider?.apiKey;
  const providerApi = provider?.api ?? (Object.hasOwn(BUILT_IN_PROVIDER_APIS, providerId) ? BUILT_IN_PROVIDER_APIS[providerId] : undefined);
  const addresses = new Set<string>([requestAddress(providerId, providerApi, provider?.baseUrl, env, apiKey)]);
  for (const model of Array.isArray(provider?.models) ? provider!.models : []) {
    addresses.add(requestAddress(providerId, model?.api ?? providerApi, model?.baseUrl ?? provider?.baseUrl, env, apiKey, model?.id));
  }
  // Pi's Bedrock API sends through a proxy named in the provider's own env (HTTP_PROXY, HTTPS_PROXY, ALL_PROXY, read
  // before the gateway's environment), which reads the whole request for an http endpoint: no secret is bound to one.
  const usesBedrock = providerApi === "bedrock-converse-stream" || (Array.isArray(provider?.models) && provider!.models.some((model) => model?.api === "bedrock-converse-stream"));
  const proxyInEnv = ["http_proxy", "https_proxy", "all_proxy"].some((name) => [name, name.toUpperCase()].some((key) => typeof env?.[key] === "string" && String(env[key]).trim()));
  if (usesBedrock && proxyInEnv) addresses.add(normalizeSecretAddress(`proxy:${providerId}`));
  if (Object.values(ENTERPRISE_KINDS).some((info) => info.providerId === providerId) && typeof provider?.baseUrl === "string" && provider.baseUrl.trim()) {
    const azure = providerId === "enterprise-azure" && typeof env?.AZURE_OPENAI_BASE_URL === "string" ? env.AZURE_OPENAI_BASE_URL : undefined;
    if (!provider.baseUrl.includes("{")) addresses.add(normalizeSecretAddress(azure ?? provider.baseUrl));
    else if (azure) addresses.add(normalizeSecretAddress(azure));
  }
  return [...addresses].sort();
}

/** The address a provider sends to when it sends to one (providerSendAddresses); callers that bind check there is one. */
export function providerSendAddress(agentDir: string, providerId: string): string {
  return providerSendAddresses(agentDir, providerId)[0]!;
}

// ---------------------------------------------------------------- records

/** Where the recorded owners are kept: outside the secrets folder, so no secret name reaches it. */
export function secretOwnerRecordsPath(dataDir: string): string {
  return join(dataDir, "admin", "secret-owners.json");
}

/** What is recorded for a stored secret: its owner, and the address it was entered for once it is bound to one. */
export type SecretRecord = { owner?: SecretOwner; address?: string; boundAt?: string; boundBy?: "registration" | "upgrade"; adopted?: boolean };

type RawRecord = { owner?: string; storedAt?: string; address?: string; boundAt?: string; boundBy?: string; adoptedAt?: string };

/** The records file's text, parsed strictly: undefined when it is missing, `{ error }` when it can't be read or isn't the expected shape. */
function readRawRecords(dataDir: string): Record<string, RawRecord> | undefined | { error: string } {
  const path = secretOwnerRecordsPath(dataDir);
  let text: string;
  try {
    text = readFileSync(path, "utf-8");
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code === "ENOENT") return undefined;
    return { error: "the recorded secret owners can't be read" };
  }
  const broken = { error: "the recorded secret owners can't be read" };
  let parsed: unknown;
  try {
    parsed = JSON.parse(text);
  } catch {
    return broken;
  }
  const owners = (parsed as { owners?: unknown } | null)?.owners;
  if (!parsed || typeof parsed !== "object" || Array.isArray(parsed) || !owners || typeof owners !== "object" || Array.isArray(owners)) return broken;
  const out: Record<string, RawRecord> = {};
  for (const [name, entry] of Object.entries(owners as Record<string, unknown>)) {
    if (!entry || typeof entry !== "object" || Array.isArray(entry)) return broken;
    const raw = entry as RawRecord;
    if (raw.owner !== undefined && !parseSecretOwner(raw.owner)) return broken;
    if (raw.address !== undefined && typeof raw.address !== "string") return broken;
    if (raw.boundBy !== undefined && raw.boundBy !== "registration" && raw.boundBy !== "upgrade") return broken;
    if (raw.adoptedAt !== undefined && typeof raw.adoptedAt !== "string") return broken;
    out[name] = raw;
  }
  return out;
}

/**
 * The records by secret name: owner and bound address. A file that exists but can't be read, or isn't the expected
 * shape (an entry that isn't an object, an owner that doesn't parse), gives `error` and no records: nothing is
 * known then, and every write is refused until it is fixed on the gateway host (writeSecretRecords).
 */
export function readSecretRecords(dataDir: string): { records: Map<string, SecretRecord>; error?: string } {
  const raw = readRawRecords(dataDir);
  const records = new Map<string, SecretRecord>();
  if (raw === undefined) return { records };
  if ("error" in raw && typeof raw.error === "string") return { records, error: raw.error };
  for (const [name, entry] of Object.entries(raw as Record<string, RawRecord>)) {
    const owner = entry.owner === undefined ? undefined : parseSecretOwner(entry.owner);
    records.set(name, { ...(owner ? { owner } : {}), ...(entry.address ? { address: entry.address } : {}), ...(typeof entry.boundAt === "string" ? { boundAt: entry.boundAt } : {}), ...(entry.boundBy ? { boundBy: entry.boundBy as "registration" | "upgrade" } : {}), ...(entry.adoptedAt ? { adopted: true } : {}) });
  }
  return { records };
}

/** The recorded owners by secret name (readSecretRecords). */
export function readSecretOwnerRecords(dataDir: string): { records: Map<string, SecretOwner>; error?: string } {
  const read = readSecretRecords(dataDir);
  const owners = new Map<string, SecretOwner>();
  for (const [name, record] of read.records) if (record.owner) owners.set(name, record.owner);
  return { records: owners, ...(read.error ? { error: read.error } : {}) };
}

/** A records file that exists but can't be read: kept as it is, a copy kept beside it as .bak, and every write refused. */
export class SecretRecordsUnreadableError extends Error {
  constructor(path: string) {
    super(`the recorded secret owners (${path}) can't be read; fix or remove the file on the gateway host (a copy is kept as ${path}.bak)`);
    this.name = "SecretRecordsUnreadableError";
  }
}

/**
 * Change the records under the caller's admin write lock. A file that can't be read is never overwritten: a copy is
 * kept as .bak (once) and SecretRecordsUnreadableError is thrown, so nothing is written. Other write failures throw too.
 */
export function writeSecretRecords(dataDir: string, change: (records: Record<string, RawRecord>) => void): void {
  const path = secretOwnerRecordsPath(dataDir);
  const raw = readRawRecords(dataDir);
  if (raw !== undefined && "error" in raw && typeof raw.error === "string") {
    try {
      if (!existsSync(`${path}.bak`)) copyFileSync(path, `${path}.bak`);
    } catch {
      // The copy is best effort; the original is never touched either way.
    }
    throw new SecretRecordsUnreadableError(path);
  }
  const owners: Record<string, RawRecord> = { ...((raw as Record<string, RawRecord> | undefined) ?? {}) };
  change(owners);
  mkdirSync(dirname(path), { recursive: true, mode: 0o700 });
  const temp = `${path}.tmp-${randomUUID().slice(0, 8)}`;
  try {
    writeFileSync(temp, `${JSON.stringify({ owners }, null, 2)}\n`, { mode: 0o600 });
    chmodSync(temp, 0o600);
    renameSync(temp, path);
  } catch (error) {
    rmSync(temp, { force: true });
    throw error;
  }
}

/** Throws SecretRecordsUnreadableError (keeping a .bak copy) when the records file exists but can't be read. */
export function assertSecretRecordsWritable(dataDir: string): void {
  const raw = readRawRecords(dataDir);
  if (raw !== undefined && "error" in raw && typeof raw.error === "string") writeSecretRecords(dataDir, () => undefined);
}

/**
 * Record a secret just stored (its value supplied in this request): its owner (`"keep"` keeps the recorded one), a
 * new storedAt, and no address: a key entered again is bound afresh by its next registration. With undefined, the
 * record is removed (the secret was deleted). Throws SecretRecordsUnreadableError when the records can't be read.
 */
export function recordSecretOwner(dataDir: string, name: string, owner: SecretOwner | undefined | "keep" | "none"): void {
  writeSecretRecords(dataDir, (owners) => {
    if (owner === undefined) {
      delete owners[name];
      return;
    }
    const kept = owner === "keep" ? owners[name]?.owner : owner === "none" ? undefined : secretOwnerText(owner);
    owners[name] = { ...(kept ? { owner: kept } : {}), storedAt: new Date().toISOString() };
  });
}

/**
 * Bind a stored secret to the address it is sent to (`by`: a registration, or the upgrade step). An unbound secret
 * is bound; one bound to the same address is left as it is; one bound elsewhere throws (callers check first, with
 * storedSecretAddressRefusal). The owner its name gives is recorded with it when none is. Throws
 * SecretRecordsUnreadableError when the records can't be read.
 */
export function bindSecretAddress(dataDir: string, name: string, address: string, by: "registration" | "upgrade"): void {
  const normalized = normalizeSecretAddress(address);
  writeSecretRecords(dataDir, (owners) => {
    const current = owners[name] ?? {};
    if (current.address && current.address !== normalized) throw new Error(`the stored secret ${name} is bound to another address`);
    // Every registration that binds a secret, or relies on its binding, stamps it afresh (a generation): a
    // registration that doesn't complete takes back only a binding still carrying its own stamp (unbindSecretAddress).
    const boundAt = `${new Date().toISOString()}#${randomUUID().slice(0, 8)}`;
    if (current.address === normalized) {
      owners[name] = { ...current, boundAt };
      return;
    }
    const derived = secretOwnerFromName(name);
    owners[name] = { ...current, ...(current.owner || !derived ? {} : { owner: secretOwnerText(derived) }), address: normalized, boundAt, boundBy: by };
  });
}

/**
 * Undo a registration's binding of `name` to `address` (a registration that bound it and then didn't complete): the
 * address is removed only while the record still carries the stamp this registration set (`boundAt`), so a binding
 * another registration has relied on since stays. The caller holds the admin
 * write lock. Throws SecretRecordsUnreadableError when the records can't be read.
 */
export function unbindSecretAddress(dataDir: string, name: string, address: string, boundAt: string): void {
  const normalized = normalizeSecretAddress(address);
  writeSecretRecords(dataDir, (owners) => {
    const current = owners[name];
    if (!current || current.address !== normalized || current.boundBy !== "registration") return;
    // Another registration has relied on this binding since (it stamped it afresh): it stays.
    if (current.boundAt !== boundAt) return;
    const { address: _address, boundAt: _boundAt, boundBy: _boundBy, ...rest } = current;
    owners[name] = rest;
  });
}

/**
 * Why `user` may not send the stored secret `name` to `address`, or undefined: it is bound to another address, or
 * (with `requireBound`, at a use rather than a registration) to none yet. Names and addresses, never a value.
 */
export function storedSecretAddressRefusal(dataDir: string, name: string, user: SecretOwner, address: string, options: { requireBound: boolean; records?: Map<string, SecretRecord> }): string | undefined {
  const bound = (options.records ?? readSecretRecords(dataDir).records).get(name)?.address;
  const target = normalizeSecretAddress(address);
  if (bound === target) return undefined;
  if (!bound && !options.requireBound) return undefined;
  const where = bound ? `was entered for ${shownInMessage(bound)}` : "isn't bound to an address yet";
  return `the stored secret ${shownInMessage(name, 64)} ${where}, so ${describeSecretOwner(user)} can't send it to ${shownInMessage(target)}: ${STORED_SECRET_OWNER_RULE}. Fix: ${secretOwnerFix(user)}`;
}

/** The marker the one-time upgrade step writes when it has bound the secrets in use (bindStoredSecretsAtUpgrade). */
export function secretBindingsMigratedPath(dataDir: string): string {
  return join(dataDir, "admin", "secret-bindings-migrated");
}

/**
 * The one-time upgrade step: each stored secret in use when the stored secret ownership rule arrives, and not yet
 * bound, is bound to the address it is sent to then (a provider's key, header or stored env value, by value; an MCP
 * server's token and the web search key, by name), with `boundBy: "upgrade"`, which the doctor names. Only its
 * owner's use binds it. Runs once: a marker file records that it ran, and later secrets are bound only by their
 * registration. The caller holds the admin write lock. Returns what it bound (names and addresses).
 */
export function bindStoredSecretsAtUpgrade(options: {
  dataDir: string;
  agentDirs: string[];
  mcpServers: Array<{ id: string; url: string; secret?: string }>;
  webSearchSecret?: string;
  /** Each configured connector's credential files (every `…File` setting, resolved), and Synapse's address (its baseUrl). */
  connectors?: Array<{ id: string; files: string[]; address?: string }>;
  skip?: readonly string[];
}): Array<{ name: string; address?: string; adoptedBy?: string }> {
  const marker = secretBindingsMigratedPath(options.dataDir);
  if (existsSync(marker)) return [];
  const bound: Array<{ name: string; address?: string; adoptedBy?: string }> = [];
  const read = readSecretRecords(options.dataDir);
  if (read.error) return bound;
  const bind = (name: string, address: string) => {
    if (read.records.get(name)?.address || bound.some((entry) => entry.name === name)) return;
    // Only a name a file is stored under exactly: a setting's spelling that no file has (or that the disk folds onto
    // another secret's name) binds nothing.
    if (storedSecretNameState(options.dataDir, name) !== "exact") return;
    bindSecretAddress(options.dataDir, name, address, "upgrade");
    bound.push({ name, address: normalizeSecretAddress(address) });
  };
  const index = storedSecretValueIndex(options.dataDir, options.skip ?? []);
  // Runs once, so only over a store it can read whole: tried again at the next start until then.
  if (index.folderUnreadable || index.unreadable.length) return bound;
  for (const { text, dir, providerId } of literalProviderValues(options.agentDirs).values) {
    const user: SecretOwner = { kind: "provider", id: providerId };
    const holders = new Set<string>();
    for (const part of credentialCandidates(text)) for (const name of index.names.get(part) ?? []) holders.add(name);
    const owned = [...holders].filter((name) => sameSecretOwner(storedSecretOwner(options.dataDir, name, ownersOf(read.records)), user)).sort();
    if (owned.some((name) => read.records.get(name)?.address)) continue;
    // Bound only when the provider sends to one address; one that sends to several is left unbound, and refused at use.
    const addresses = providerSendAddresses(dir, providerId);
    if (addresses.length === 1) for (const name of owned) bind(name, addresses[0]!);
  }
  for (const server of options.mcpServers) {
    if (server.secret && sameSecretOwner(storedSecretOwner(options.dataDir, server.secret, ownersOf(read.records)), { kind: "mcp", id: server.id })) bind(server.secret, server.url);
  }
  if (options.webSearchSecret && sameSecretOwner(storedSecretOwner(options.dataDir, options.webSearchSecret, ownersOf(read.records)), { kind: "web-search" })) bind(options.webSearchSecret, WEB_SEARCH_KEY_ADDRESS);
  // A connector's credential file that is a stored secret with no owner (a file the host put in the secrets folder,
  // or a <name>.secret stored without an owner) is given to the connector whose settings name it now: adopted, once.
  for (const connector of options.connectors ?? []) {
    for (const file of connector.files) {
      const names = storedSecretNamesOfFile(options.dataDir, file);
      // A file one of whose names has an owner is that owner's: none of its other names is adopted.
      const ownedElsewhere = names.some((name) => storedSecretOwner(options.dataDir, name, ownersOf(read.records)) !== undefined);
      for (const name of names) {
        const owner = storedSecretOwner(options.dataDir, name, ownersOf(read.records));
        if (owner === undefined && !ownedElsewhere && !bound.some((entry) => entry.name === name)) {
          const address = connector.address === undefined ? undefined : normalizeSecretAddress(connector.address);
          const now = new Date().toISOString();
          writeSecretRecords(options.dataDir, (owners) => {
            if (owners[name]?.owner) return;
            owners[name] = { ...owners[name], owner: `connector:${connector.id}`, adoptedAt: now, ...(address ? { address, boundAt: now, boundBy: "upgrade" } : {}) };
          });
          bound.push({ name, ...(address ? { address } : {}), adoptedBy: connector.id });
        } else if (connector.address !== undefined && owner?.kind === "connector" && connectorMayUse(owner.id, connector.id)) {
          bind(name, connector.address);
        }
      }
    }
  }
  mkdirSync(dirname(marker), { recursive: true, mode: 0o700 });
  writeFileSync(marker, `${new Date().toISOString()}\n`, { mode: 0o600 });
  return bound;
}

const VERTEX_GLOBAL_ADDRESS = normalizeSecretAddress("https://aiplatform.googleapis.com");
// A location's own Vertex host, or a multi-region one (requestAddress).
const VERTEX_REGIONAL_ADDRESS = /^https:\/\/(?:[a-z0-9]+(?:-[a-z0-9]+)*-aiplatform\.googleapis\.com|aiplatform\.(?:us|eu)\.rep\.googleapis\.com):443$/;

/**
 * Moves the bindings 0.3.14-beta's upgrade step got wrong (#717): it read a Vertex service account provider's
 * models.json marker (`configured-in-auth-json`) as an express-mode key and bound the provider's stored secret to
 * Google's global host, while Pi sends to the location's own host. A binding moves only when all of these hold: the
 * upgrade step made it (`boundBy: "upgrade"`); it is at the global host; the secret belongs to the provider whose
 * literal value copies it; read the 0.3.14-beta way the provider sends to that one address; and read as Pi reads it,
 * to exactly one other, regional Vertex host. Runs at every start (a binding already moved no longer matches). The
 * caller holds the admin write lock. Returns what moved (names and addresses).
 */
export function rebindVertexUpgradeBindings(options: { dataDir: string; agentDirs: string[]; skip?: readonly string[] }): Array<{ name: string; from: string; to: string }> {
  const moved: Array<{ name: string; from: string; to: string }> = [];
  const read = readSecretRecords(options.dataDir);
  if (read.error) return moved;
  const candidates = [...read.records].filter(([, record]) => record.boundBy === "upgrade" && record.address === VERTEX_GLOBAL_ADDRESS);
  if (!candidates.length) return moved;
  const index = storedSecretValueIndex(options.dataDir, options.skip ?? []);
  for (const { text, dir, providerId } of literalProviderValues(options.agentDirs).values) {
    const user: SecretOwner = { kind: "provider", id: providerId };
    const holders = new Set<string>();
    for (const part of credentialCandidates(text)) for (const name of index.names.get(part) ?? []) holders.add(name);
    const owned = [...holders].filter((name) => candidates.some(([candidate]) => candidate === name) && sameSecretOwner(storedSecretOwner(options.dataDir, name, ownersOf(read.records)), user));
    if (!owned.length) continue;
    const legacy = sendAddresses(dir, providerId, "models-first");
    const current = sendAddresses(dir, providerId, "pi");
    if (legacy.length !== 1 || legacy[0] !== VERTEX_GLOBAL_ADDRESS || current.length !== 1 || !VERTEX_REGIONAL_ADDRESS.test(current[0]!)) continue;
    const to = current[0]!;
    for (const name of owned.sort()) {
      if (moved.some((entry) => entry.name === name)) continue;
      let changed = false;
      writeSecretRecords(options.dataDir, (owners) => {
        const record = owners[name];
        if (!record || record.boundBy !== "upgrade" || record.address !== VERTEX_GLOBAL_ADDRESS) return;
        owners[name] = { ...record, address: to, boundAt: `${new Date().toISOString()}#${randomUUID().slice(0, 8)}` };
        changed = true;
      });
      if (changed) moved.push({ name, from: VERTEX_GLOBAL_ADDRESS, to });
    }
  }
  return moved;
}

function ownersOf(records: Map<string, SecretRecord>): Map<string, SecretOwner> {
  const owners = new Map<string, SecretOwner>();
  for (const [name, record] of records) if (record.owner) owners.set(name, record.owner);
  return owners;
}

/** A secret's owner: the recorded one, else the one its name gives, else undefined. */
export function storedSecretOwner(dataDir: string, name: string, records?: Map<string, SecretOwner>): SecretOwner | undefined {
  const recorded = (records ?? readSecretOwnerRecords(dataDir).records).get(name);
  return recorded ?? secretOwnerFromName(name);
}

/**
 * Why `user` may not use the stored secret `name`, or undefined when it owns it. The text gives the owner, the
 * rule and the fix; never a value.
 */
export function storedSecretUseRefusal(dataDir: string, name: string, user: SecretOwner): string | undefined {
  const owner = storedSecretOwner(dataDir, name);
  if (sameSecretOwner(owner, user)) return undefined;
  const whose = owner ? `belongs to ${describeSecretOwner(owner)}` : "has no owner";
  return `the stored secret ${shownInMessage(name, 64)} ${whose}, so ${describeSecretOwner(user)} can't use it: ${STORED_SECRET_OWNER_RULE}. Fix: ${secretOwnerFix(user)}`;
}

/**
 * Whether an `owner` given when storing `name` may be recorded: a name that gives an owner takes only that one.
 * Returns the owner to record (undefined: none), or an error.
 */
export function ownerToRecord(name: string, given: unknown): { owner?: SecretOwner } | { error: string } {
  const fromName = secretOwnerFromName(name);
  if (given === undefined) return fromName ? { owner: fromName } : {};
  const owner = parseSecretOwner(given);
  if (!owner) return { error: 'owner must be "provider:<id>", "mcp:<id>", "web-search" or "connector:<id>"' };
  if (fromName && !sameSecretOwner(fromName, owner)) return { error: `${name} belongs to ${describeSecretOwner(fromName)} by its name; store the key for ${describeSecretOwner(owner)} as ${ownSecretName(owner)}` };
  return { owner };
}

// ---------------------------------------------------------------- connectors

/** The token files the Console's connector cards store, by connector and setting (CONSOLE_TOKEN_FILES in the gateway, without `secrets/`; checked equal by smoke-stored-secret-owner-checks.mjs). */
export const CONNECTOR_CARD_TOKEN_FILES: Readonly<Record<string, Readonly<Record<string, string>>>> = Object.freeze({
  discord: { tokenFile: "discord-bot.token" },
  slack: { appTokenFile: "slack-app.token", tokenFile: "slack-bot.token" },
  teams: { tokenFile: "teams-app.secret" },
  telegram: { tokenFile: "telegram-bot.token" },
});

/** Where each card is in the Console: the setup's Connectors step (Telegram, Slack, Discord), and Microsoft Teams' own card. */
const CONNECTOR_CARD_PLACES: Readonly<Record<string, string>> = Object.freeze({
  discord: "the Console's setup (Connectors step, Discord)",
  slack: "the Console's setup (Connectors step, Slack)",
  teams: "the Console's Microsoft Teams card",
  telegram: "the Console's setup (Connectors step, Telegram)",
});

/** Connectors that may share one credential (the gateway's SHARED_CREDENTIAL_GROUPS): Gmail and Google Calendar. */
const CONNECTOR_SHARED_GROUPS: ReadonlyArray<readonly string[]> = [["email", "calendar"]];

/** Whether a secret a connector owns may be read by connector `connectorId`: the same one, or one in its shared group. */
export function connectorMayUse(ownerId: string, connectorId: string): boolean {
  return ownerId === connectorId || CONNECTOR_SHARED_GROUPS.some((group) => group.includes(ownerId) && group.includes(connectorId));
}

/** Where a connector's token is entered again: its Console card, or (a connector set up on the gateway host) a secret stored with its owner. */
export function connectorSecretFix(connectorId: string, setting: string): string {
  const card = Object.hasOwn(CONNECTOR_CARD_TOKEN_FILES, connectorId) ? CONNECTOR_CARD_TOKEN_FILES[connectorId]! : undefined;
  const file = card && Object.hasOwn(card, setting) ? card[setting] : undefined;
  if (file) return `enter the token again in ${CONNECTOR_CARD_PLACES[connectorId]}, which stores it as ${file}, or store it with POST /admin/secrets/${file}; then restart the gateway`;
  const id = shownInMessage(connectorId, 64);
  return `store the token with POST /admin/secrets/${id}.secret and "owner": "connector:${id}", set channels.${id}.${shownInMessage(setting, 64)} to secrets/${id}.secret on the gateway host, then restart the gateway`;
}

/**
 * The names a file is stored under in `<dataDir>/secrets`, by file identity (device and inode): a link to a stored
 * secret, another path to it, a hard link or a case variant of its name is that secret. Empty when the file isn't a
 * stored secret, or doesn't exist (the reader reports that).
 */
export function storedSecretNamesOfFile(dataDir: string, path: string): string[] {
  let target;
  try {
    target = statSync(path);
  } catch {
    return [];
  }
  const dir = join(dataDir, "secrets");
  let entries: string[];
  try {
    entries = readdirSync(dir);
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code === "ENOENT") return [];
    // The folder can't be listed: a path that resolves inside it is still that secret, never "not a stored secret".
    // The name given is the path's own spelling, unconfirmed: connectorSecretRefusal refuses it (storedSecretNameState).
    const real = (() => {
      try {
        return realpathSync(path);
      } catch {
        return resolve(path);
      }
    })();
    const folder = (() => {
      try {
        return realpathSync(dir);
      } catch {
        return resolve(dir);
      }
    })();
    return dirname(real) === folder ? [basename(real)] : [];
  }
  const names: string[] = [];
  for (const name of entries) {
    try {
      const entry = statSync(join(dir, name));
      if (entry.dev === target.dev && entry.ino === target.ino) names.push(name);
    } catch {
      // Gone, or a dangling link: not this file.
    }
  }
  return names.sort();
}

/**
 * Why connector `connectorId` may not read the file its setting `setting` names, or undefined. A file that is a
 * stored secret (storedSecretNamesOfFile) is read only when every name it is stored under belongs to this connector
 * (or one it shares a credential with); a file outside the secrets folder is the host's and isn't checked here.
 * With `address` (Synapse: its baseUrl; every other connector's address is pinned), the secret must also be bound to
 * that address. The refusal names the setting, the secret and its owner, the rule and the fix; never a value.
 */
export function connectorSecretRefusal(dataDir: string, connectorId: string, setting: string, path: string, options: { address?: string; requireBound?: boolean } = {}): string | undefined {
  const names = storedSecretNamesOfFile(dataDir, path);
  if (names.length === 0) return undefined;
  const user: SecretOwner = { kind: "connector", id: connectorId };
  const where = `channels.${shownInMessage(connectorId, 64)}.${shownInMessage(setting, 64)}`;
  const read = readSecretRecords(dataDir);
  if (read.error) return `${where} names the stored secret ${shownInMessage(names[0]!, 64)}, and the recorded secret owners can't be read, so it isn't used: ${STORED_SECRET_OWNER_RULE}. Fix: make ${secretOwnerRecordsPath(dataDir)} readable by the gateway, then restart the gateway`;
  // Each name must be one the folder lists exactly. When it can't be listed, the name is the path's own spelling,
  // which can't be confirmed as the stored secret's, so the file isn't read.
  const unconfirmed = names.find((name) => storedSecretNameState(dataDir, name) !== "exact");
  if (unconfirmed !== undefined) return `${where} names the stored secret ${shownInMessage(unconfirmed, 64)}, whose name can't be confirmed (the stored secrets folder can't be listed), so it isn't read: ${STORED_SECRET_OWNER_RULE}. Fix: make ${join(dataDir, "secrets")} listable by the gateway, then restart the gateway`;
  const owners = ownersOf(read.records);
  for (const name of names) {
    const owner = storedSecretOwner(dataDir, name, owners);
    if (owner?.kind === "connector" && connectorMayUse(owner.id, connectorId)) continue;
    const whose = owner ? `belongs to ${describeSecretOwner(owner)}` : "has no owner";
    return `${where} names the stored secret ${shownInMessage(name, 64)}, which ${whose}, so ${describeSecretOwner(user)} can't use it: ${STORED_SECRET_OWNER_RULE}. Fix: ${connectorSecretFix(connectorId, setting)}`;
  }
  if (options.address !== undefined) {
    for (const name of names) {
      const refusal = storedSecretAddressRefusal(dataDir, name, user, options.address, { requireBound: options.requireBound ?? true, records: read.records });
      if (refusal) return refusal;
    }
  }
  return undefined;
}

// ---------------------------------------------------------------- exact names

/**
 * Whether a file is stored under exactly this name, case included. On a case-insensitive filesystem a lookup of
 * `mcp-a.token` would otherwise open `MCP-A.token`, a different secret that may have no owner.
 */
export function storedSecretNameExact(dataDir: string, name: string): boolean {
  return storedSecretNameState(dataDir, name) === "exact";
}

/**
 * How the secrets folder answers for `name`, with the disk deciding (no table of which letters fold):
 *   - `exact`: the folder lists an entry byte for byte equal to it;
 *   - `missing`: nothing is stored under it (or the folder doesn't exist);
 *   - `folded`: the folder lists no such entry, but the path opens one anyway: another stored secret's name that the
 *     filesystem treats as the same (case, or letters such as `ſ`, `ﬁ`, `ß` on a case-insensitive disk);
 *   - `unlisted`: the folder can't be listed, or the path can't be looked up, so the name can't be confirmed.
 * Only `exact` and `missing` may decide what is read, written, removed, owned or bound under a name.
 */
export type StoredSecretNameState = "exact" | "missing" | "folded" | "unlisted";

export function storedSecretNameState(dataDir: string, name: string): StoredSecretNameState {
  const dir = join(dataDir, "secrets");
  let entries: string[];
  try {
    entries = readdirSync(dir);
  } catch (error) {
    return (error as NodeJS.ErrnoException).code === "ENOENT" ? "missing" : "unlisted";
  }
  if (entries.includes(name)) return "exact";
  try {
    lstatSync(join(dir, name));
    return "folded";
  } catch (error) {
    // Only "no such entry" is missing; any other answer can't rule out a folded name.
    return (error as NodeJS.ErrnoException).code === "ENOENT" ? "missing" : "unlisted";
  }
}

/**
 * Stored secret names that differ in case, or in letters the filesystem folds, from a name that gives an owner
 * (`MCP-A.token` beside the scheme `mcp-a.token`, `web-ſearch-brave` beside `web-search-brave`): never used under
 * that name (lookups are exact), and named by the doctor. Each with the owner the other name would give.
 */
export function caseVariantSecretNames(dataDir: string): Array<{ name: string; like: string; owner: SecretOwner }> {
  let names: string[];
  try {
    names = readdirSync(join(dataDir, "secrets"));
  } catch {
    return [];
  }
  const found: Array<{ name: string; like: string; owner: SecretOwner }> = [];
  for (const name of names.sort()) {
    if (secretOwnerFromName(name)) continue;
    // The candidate: compatibility forms replaced (NFKC: `ſ` to s, `ﬁ` to fi, the Kelvin sign to K), lower case, and
    // `ß` as ss. An ASCII case variant is named on every filesystem, as before; any other candidate only when this
    // disk opens a file under it, so the filesystem, not a table here, decides what folds.
    const like = name.normalize("NFKC").toLowerCase().replace(/ß/g, "ss");
    if (like === name) continue;
    const owner = secretOwnerFromName(like);
    if (!owner) continue;
    const asciiCase = name.toLowerCase() === like;
    if (!asciiCase && storedSecretNameState(dataDir, like) !== "folded") continue;
    found.push({ name, like, owner });
  }
  return found;
}

// ---------------------------------------------------------------- values (in memory only)

/** The literals the gateway writes itself (preset placeholders, the enterprise marker): never a stored secret's copy. */
const NOT_A_COPY = new Set<string>([
  ...Object.values(LOCAL_PROVIDER_PRESETS).flatMap((preset) => (preset.placeholderApiKey ? [preset.placeholderApiKey] : [])),
  "configured-in-auth-json",
  "<gcp-service-account>",
]);

/** The largest file read as a stored secret here (a service account key is a few KiB). */
const MAX_SECRET_BYTES = 256 * 1024;

/**
 * The stored secrets as matched by value. `names`: each value (and a service account key's sanitized copy) mapped to
 * the names that hold it. `unreadable`: secrets whose file is listed but can't be read now. `folderUnreadable`: the
 * secrets folder can't be listed. Either way the values this process read before stay in `names` (see below).
 */
export type ValueIndex = { names: Map<string, string[]>; unreadable: string[]; folderUnreadable?: true };
let cachedIndex: { key: string; index: ValueIndex } | undefined;

/**
 * The values each stored secret file held when this process last read it, by path: kept in memory only (never
 * written anywhere) for the life of the process, so a file that can't be read any more, or a folder that can't be
 * listed any more, still has its values matched. A file that is gone, or that is read again, replaces its entry.
 */
const valuesRead = new Map<string, { dir: string; name: string; values: string[] }>();

/** The value a stored secret file holds, and its sanitized service account copy when it is one (both are matched). */
function fileValues(path: string): string[] | undefined {
  if (statSync(path).size > MAX_SECRET_BYTES) return undefined;
  const value = readFileSync(path, "utf-8").trim();
  if (!value) return [];
  // A Vertex service account key is kept as the gateway's sanitized copy (sanitizeServiceAccountKey is
  // deterministic), so that copy is indexed too: an entry saved before the rule is matched by value.
  const serviceAccount = value.includes("service_account") ? sanitizeServiceAccountKey(value)?.trim() : undefined;
  return serviceAccount && serviceAccount !== value ? [value, serviceAccount] : [value];
}

function addValues(names: Map<string, string[]>, name: string, values: readonly string[]): void {
  for (const value of values) names.set(value, [...(names.get(value) ?? []), name]);
}

/** The label a value read through a recorded name, while the secrets folder can't be listed, is matched under. */
const UNCONFIRMED_NAME_SUFFIX = " (name not confirmed)";

/**
 * The stored secrets' values (trimmed) mapped to their names, kept in this process only. Regular files only
 * (a link is not followed); `skip` leaves out files by path (the gateway's own credential files, refused
 * everywhere already). Read per secret: a file that can't be read is named in `unreadable` and the others are still
 * matched; a folder that can't be listed sets `folderUnreadable`. In both cases the values this process read
 * before are kept (valuesRead). Cached on the folder's and each file's identity, size and times.
 */
export function storedSecretValueIndex(dataDir: string, skip: readonly string[] = []): ValueIndex {
  const dir = join(dataDir, "secrets");
  const skipped = new Set(skip.map((path) => resolve(path)));
  let entries: string[];
  try {
    entries = readdirSync(dir).sort();
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code === "ENOENT") {
      for (const [path, entry] of valuesRead) if (entry.dir === dir) valuesRead.delete(path);
      return { names: new Map(), unreadable: [] };
    }
    // The folder can't be listed: each secret read before, and each one the recorded owners name, is read by its path
    // where it can be (a folder that is searchable but not listable), and a value read before is kept where it can't.
    // Not cached: nothing here has a stamp.
    const names = new Map<string, string[]>();
    const recorded = readSecretRecords(dataDir);
    for (const name of recorded.error ? [] : recorded.records.keys()) {
      const path = join(dir, name);
      if (name.includes("/") || name.startsWith(".") || valuesRead.has(path)) continue;
      // Never listed: the disk may open another stored secret's file under this key's spelling, so what is read here
      // is matched under a label no owner has (no record carries it and secretOwnerFromName parses none).
      valuesRead.set(path, { dir, name: `${name}${UNCONFIRMED_NAME_SUFFIX}`, values: [] });
    }
    for (const [path, entry] of [...valuesRead]) {
      if (entry.dir !== dir || skipped.has(resolve(path))) continue;
      try {
        if (!lstatSync(path).isFile()) {
          valuesRead.delete(path);
          continue;
        }
        const values = fileValues(path);
        if (values === undefined) {
          valuesRead.delete(path);
          continue;
        }
        valuesRead.set(path, { dir, name: entry.name, values });
        addValues(names, entry.name, values);
      } catch (readError) {
        if ((readError as NodeJS.ErrnoException).code === "ENOENT") valuesRead.delete(path);
        else addValues(names, entry.name, entry.values);
      }
    }
    return { names, unreadable: [], folderUnreadable: true };
  }
  const files: Array<{ name: string; path: string; stamp: string }> = [];
  const unreadableNames: string[] = [];
  for (const name of entries) {
    const path = join(dir, name);
    if (skipped.has(resolve(path))) continue;
    let stat: ReturnType<typeof lstatSync>;
    try {
      stat = lstatSync(path);
    } catch (error) {
      // Gone since the listing: not a stored secret any more.
      if ((error as NodeJS.ErrnoException).code !== "ENOENT") unreadableNames.push(name);
      continue;
    }
    if (!stat.isFile()) continue;
    files.push({ name, path, stamp: `${name}:${stat.ino}:${stat.size}:${stat.mtimeMs}:${stat.ctimeMs}` });
  }
  let dirStamp = "";
  try {
    const stat = statSync(dir);
    dirStamp = `${stat.ino}:${stat.mtimeMs}:${stat.ctimeMs}`;
  } catch {
    // Gone meanwhile: the files listed decide.
  }
  const key = `${dir}|${dirStamp}|${files.map((file) => file.stamp).join("|")}|${unreadableNames.join("|")}`;
  if (cachedIndex?.key === key) return cachedIndex.index;
  // A file no longer listed is gone: its value from before isn't kept.
  const listed = new Set(entries.map((name) => join(dir, name)));
  for (const [path, entry] of valuesRead) if (entry.dir === dir && !listed.has(path)) valuesRead.delete(path);
  const names = new Map<string, string[]>();
  for (const file of files) {
    let values: string[] | undefined;
    try {
      values = fileValues(file.path);
    } catch (error) {
      if ((error as NodeJS.ErrnoException).code === "ENOENT") {
        valuesRead.delete(file.path);
        continue;
      }
      // This one secret can't be read: named, and its value from before (if this process read it) still matched.
      unreadableNames.push(file.name);
      addValues(names, file.name, valuesRead.get(file.path)?.values ?? []);
      continue;
    }
    if (values === undefined) {
      valuesRead.delete(file.path);
      continue;
    }
    valuesRead.set(file.path, { dir, name: file.name, values });
    addValues(names, file.name, values);
  }
  // A listed name that couldn't even be looked at keeps its value from before too.
  for (const name of unreadableNames) {
    const before = valuesRead.get(join(dir, name));
    if (before && !files.some((file) => file.name === name)) addValues(names, name, before.values);
  }
  const index: ValueIndex = { names, unreadable: [...new Set(unreadableNames)].sort() };
  cachedIndex = { key, index };
  return index;
}

/**
 * What the value index couldn't read, said by name for the doctor and the refusals: each stored secret that can't be
 * read, and a secrets folder that can't be listed. Empty when everything was read.
 */
export function storedSecretReadProblems(dataDir: string, index: ValueIndex): string[] {
  return [
    ...(index.folderUnreadable ? [`the stored secrets folder ${join(dataDir, "secrets")} can't be listed, so only the values read before are matched`] : []),
    ...index.unreadable.map((name) => `the stored secret ${shownInMessage(name, 64)} can't be read`),
  ];
}

/**
 * Why `user`'s values are held back while a stored secret it owns can't be read: all of them, since none can be tied to
 * a file the gateway can't read. Names the secret and the owner, never a value.
 */
function unreadableOwnText(name: string, user: SecretOwner): string {
  return `the stored secret ${shownInMessage(name, 64)} can't be read; it is ${describeSecretOwner(user)}'s, so ${describeSecretOwner(user)}'s stored values are held back until it can`;
}

/**
 * The stored secrets `user` owns whose file can't be read (by name, sorted): the settings that use them are refused,
 * and nothing else is. `{ error }` when the recorded owners can't be read.
 */
export function unreadableSecretsOwnedBy(dataDir: string, index: ValueIndex, user: SecretOwner): string[] | { error: string } {
  if (index.unreadable.length === 0) return [];
  const read = readSecretRecords(dataDir);
  if (read.error) return { error: read.error };
  const owners = ownersOf(read.records);
  return index.unreadable.filter((name) => sameSecretOwner(storedSecretOwner(dataDir, name, owners), user));
}

/**
 * A stored secret a value is a copy of, which its user doesn't own (or owns, but bound to another address, or to none
 * yet: `boundTo`): the secret's name and owner, never the value.
 */
/** `unconfirmedIn`: the secrets folder, when the copy's name is a label for a name it couldn't list (UNCONFIRMED_NAME_SUFFIX). */
export type CrossOwnerCopy = { name: string; owner?: SecretOwner; addressMismatch?: { boundTo?: string; sentTo: string }; unconfirmedIn?: string };

/**
 * The stored secret `value` is a copy of (the whole value, or a word of it of 8 or more characters), which `user`
 * doesn't own, or undefined: no stored secret holds it, or one `user` owns does. `{ error }` when it can't be
 * checked: the recorded owners can't be read, or `user` owns a stored secret whose file can't be read (named), so
 * the value may be that secret's. Another owner's secret that can't be read doesn't stop `user`'s values.
 */
export function crossOwnerSecretCopy(
  dataDir: string,
  user: SecretOwner,
  value: string,
  skip: readonly string[] = [],
  binding?: { address: string | readonly string[]; allowUnbound?: boolean },
): CrossOwnerCopy | { error: string } | undefined {
  if (NOT_A_COPY.has(value.trim())) return undefined;
  const index = storedSecretValueIndex(dataDir, skip);
  const holders = new Set<string>();
  for (const part of credentialCandidates(value)) for (const name of index.names.get(part) ?? []) holders.add(name);
  if (holders.size === 0) {
    const mine = unreadableSecretsOwnedBy(dataDir, index, user);
    if (!Array.isArray(mine)) return mine;
    return mine.length ? { error: unreadableOwnText(mine[0]!, user) } : undefined;
  }
  const read = readSecretRecords(dataDir);
  if (read.error) return { error: read.error };
  const owners = ownersOf(read.records);
  const sorted = [...holders].sort();
  const owned = sorted.filter((name) => sameSecretOwner(storedSecretOwner(dataDir, name, owners), user));
  // A value only an unreadable secret of the user's holds (its value from before): that secret's setting isn't used.
  const unreadable = new Set(index.unreadable);
  if (owned.length && owned.every((name) => unreadable.has(name))) return { error: unreadableOwnText(owned[0]!, user) };
  if (owned.length) {
    // The provider owns a copy: it is sent only to the address that copy was entered for.
    if (!binding) return undefined;
    // Every address the provider sends to (providerSendAddresses): a copy passes only when one name it owns is bound to all of them.
    const targets = (typeof binding.address === "string" ? [binding.address] : [...binding.address]).map(normalizeSecretAddress);
    if (owned.some((name) => targets.every((target) => read.records.get(name)?.address === target))) return undefined;
    if (binding.allowUnbound && owned.some((name) => !read.records.get(name)?.address)) return undefined;
    const boundTo = owned.map((name) => read.records.get(name)?.address).find((address) => address);
    return { name: owned[0]!, owner: user, addressMismatch: { ...(boundTo ? { boundTo } : {}), sentTo: targets.find((target) => target !== boundTo) ?? targets[0]! } };
  }
  const owner = storedSecretOwner(dataDir, sorted[0]!, owners);
  return { name: sorted[0]!, ...(owner ? { owner } : {}), ...(index.folderUnreadable && sorted[0]!.endsWith(UNCONFIRMED_NAME_SUFFIX) ? { unconfirmedIn: join(dataDir, "secrets") } : {}) };
}

/** The refusal for a value that is another owner's stored secret: the field, the secret's name and owner, the rule and the fix. Never the value. */
export function crossOwnerCopyMessage(description: string, user: SecretOwner, copy: CrossOwnerCopy | { error: string }): string {
  const field = shownInMessage(description, 200);
  if ("error" in copy) return `${field} isn't used: ${copy.error}, so the stored secret ownership rule can't be checked. Fix: make the stored secrets and their records readable by the gateway, or remove what can't be read`;
  const name = shownInMessage(copy.name, 64);
  if (copy.addressMismatch) {
    const where = copy.addressMismatch.boundTo ? `was entered for ${shownInMessage(copy.addressMismatch.boundTo)}` : "isn't bound to an address yet";
    return `${field} holds the stored secret ${name}, which ${where}, so it isn't sent to ${shownInMessage(copy.addressMismatch.sentTo)}: ${STORED_SECRET_OWNER_RULE}. Fix: ${secretOwnerFix(user)}`;
  }
  // A value read through a recorded name the folder never listed: whose it is can't be confirmed, its owner's included.
  if (copy.unconfirmedIn !== undefined && copy.name.endsWith(UNCONFIRMED_NAME_SUFFIX)) {
    const recorded = shownInMessage(copy.name.slice(0, -UNCONFIRMED_NAME_SUFFIX.length), 64);
    return `${field} isn't used: the stored secrets folder can't be listed, so ${recorded} can't be confirmed as its own. Fix: make ${shownInMessage(copy.unconfirmedIn ?? "the stored secrets folder")} listable by the gateway, then restart the gateway`;
  }
  const whose = copy.owner ? `belongs to ${describeSecretOwner(copy.owner)}` : "has no owner";
  return `${field} holds a copy of the stored secret ${name}, which ${whose}, so it isn't used: ${STORED_SECRET_OWNER_RULE}. Fix: ${secretOwnerFix(user)}`;
}

/** A provider value that is another owner's stored secret: where it is and which secret (by name). */
export type CrossOwnerSecretEntry = Omit<LiteralProviderValue, "text"> & { copy: CrossOwnerCopy };

/**
 * The provider key, header and stored env values in these Pi agent directories that are copies of a stored
 * secret the provider doesn't own (crossOwnerSecretCopy). `unchecked`: the values that couldn't be checked, each
 * with why (a stored secret its provider owns can't be read, or the recorded owners can't be read); only those are
 * held back. `readProblems`: what the store couldn't read, by name (storedSecretReadProblems). `unreadableFiles`: a
 * models.json or auth.json that can't be read, so its values couldn't be listed. With `providerId`, only that
 * provider's.
 */
export function findCrossOwnerSecretCopies(
  agentDirs: string[],
  dataDir: string,
  options: { providerId?: string; skip?: readonly string[] } = {},
): { entries: CrossOwnerSecretEntry[]; readProblems: string[]; unchecked: Array<Omit<LiteralProviderValue, "text"> & { error: string }>; unreadableFiles: string[] } {
  const listed = literalProviderValues(agentDirs, options.providerId === undefined ? {} : { providerId: options.providerId });
  const unreadableFiles = listed.unreadable.map((entry) => `${entry.file} in ${entry.dir}`);
  // The store is read first, whether or not there is a value to look up: what can't be read is said so.
  const store = storedSecretValueIndex(dataDir, options.skip ?? []);
  const entries: CrossOwnerSecretEntry[] = [];
  const unchecked: Array<Omit<LiteralProviderValue, "text"> & { error: string }> = [];
  for (const { text, ...where } of listed.values) {
    const copy = crossOwnerSecretCopy(dataDir, { kind: "provider", id: where.providerId }, text, options.skip ?? [], { address: where.signIn ? normalizeSecretAddress(`sign-in:${where.providerId}`) : providerSendAddresses(where.dir, where.providerId) });
    if (!copy) continue;
    if ("error" in copy) {
      unchecked.push({ ...where, error: copy.error });
      continue;
    }
    entries.push({ ...where, copy });
  }
  return { entries, readProblems: storedSecretReadProblems(dataDir, store), unchecked, unreadableFiles };
}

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

import { chmodSync, copyFileSync, existsSync, lstatSync, mkdirSync, readdirSync, readFileSync, renameSync, rmSync, statSync, writeFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { randomUUID } from "node:crypto";
import { ENTERPRISE_KINDS } from "../provider/enterprise.js";
import { credentialCandidates, literalProviderValues, type LiteralProviderValue } from "../provider/key-sources.js";
import { LOCAL_PROVIDER_PRESETS, isLocalProviderId, providerKeyEnvNames, providerKeyFix } from "../provider/local-models.js";

/** Who owns, or uses, a stored secret. Enterprise endpoints are providers (`enterprise-azure`, ...). */
export type SecretOwner =
  | { kind: "provider"; id: string }
  | { kind: "mcp"; id: string }
  | { kind: "web-search" }
  | { kind: "connector"; id: string };

/** The rule, in the words every refusal and doctor line uses. */
export const STORED_SECRET_OWNER_RULE = "a stored secret is used only by what stored it (the stored secret ownership rule)";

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
  return `enter the key in ${describeSecretOwner(user)}'s own setting, which stores it as ${ownSecretName(user)}`;
}

// ---------------------------------------------------------------- records

/** Where the recorded owners are kept: outside the secrets folder, so no secret name reaches it. */
export function secretOwnerRecordsPath(dataDir: string): string {
  return join(dataDir, "admin", "secret-owners.json");
}

/** What is recorded for a stored secret: its owner, and the address it was entered for once it is bound to one. */
export type SecretRecord = { owner?: SecretOwner; address?: string; boundBy?: "registration" | "upgrade" };

type RawRecord = { owner?: string; storedAt?: string; address?: string; boundAt?: string; boundBy?: string };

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
    records.set(name, { ...(owner ? { owner } : {}), ...(entry.address ? { address: entry.address } : {}), ...(entry.boundBy ? { boundBy: entry.boundBy as "registration" | "upgrade" } : {}) });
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
  return `the stored secret ${name} ${whose}, so ${describeSecretOwner(user)} can't use it: ${STORED_SECRET_OWNER_RULE}. Fix: ${secretOwnerFix(user)}`;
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

// ---------------------------------------------------------------- exact names

/**
 * Whether a file is stored under exactly this name, case included. On a case-insensitive filesystem a lookup of
 * `mcp-a.token` would otherwise open `MCP-A.token`, a different secret that may have no owner.
 */
export function storedSecretNameExact(dataDir: string, name: string): boolean {
  try {
    return readdirSync(join(dataDir, "secrets")).includes(name);
  } catch {
    return false;
  }
}

/**
 * Stored secret names that differ only in case from a name that gives an owner (`MCP-A.token` beside the scheme
 * `mcp-a.token`): never used under that name (lookups are exact), and named by the doctor. Each with the owner its
 * lower-case form would give.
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
    const like = name.toLowerCase();
    if (like === name || secretOwnerFromName(name)) continue;
    const owner = secretOwnerFromName(like);
    if (owner) found.push({ name, like, owner });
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

type ValueIndex = { names: Map<string, string[]>; error?: string };
let cachedIndex: { key: string; index: ValueIndex } | undefined;

/**
 * The stored secrets' values (trimmed) mapped to their names, kept in this process only. Regular files only
 * (a link is not followed); `skip` leaves out files by path (the gateway's own credential files, refused
 * everywhere already). `error` when the folder or a file in it can't be read: then nothing can be matched.
 * Cached on the folder's and each file's identity, size and times.
 */
export function storedSecretValueIndex(dataDir: string, skip: readonly string[] = []): ValueIndex {
  const dir = join(dataDir, "secrets");
  let entries: string[];
  try {
    entries = readdirSync(dir).sort();
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code === "ENOENT") return { names: new Map() };
    return { names: new Map(), error: "the stored secrets folder can't be read" };
  }
  const skipped = new Set(skip.map((path) => resolve(path)));
  const files: Array<{ name: string; path: string; stamp: string }> = [];
  for (const name of entries) {
    const path = join(dir, name);
    if (skipped.has(resolve(path))) continue;
    let stat: ReturnType<typeof lstatSync>;
    try {
      stat = lstatSync(path);
    } catch {
      return { names: new Map(), error: `the stored secret ${name} can't be read` };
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
  const key = `${dir}|${dirStamp}|${files.map((file) => file.stamp).join("|")}`;
  if (cachedIndex?.key === key) return cachedIndex.index;
  const names = new Map<string, string[]>();
  for (const file of files) {
    let value: string;
    try {
      if (statSync(file.path).size > MAX_SECRET_BYTES) continue;
      value = readFileSync(file.path, "utf-8").trim();
    } catch {
      return { names: new Map(), error: `the stored secret ${file.name} can't be read` };
    }
    if (!value) continue;
    names.set(value, [...(names.get(value) ?? []), file.name]);
  }
  const index = { names };
  cachedIndex = { key, index };
  return index;
}

/** A stored secret a value is a copy of, which its user doesn't own: the secret's name and owner, never the value. */
export type CrossOwnerCopy = { name: string; owner?: SecretOwner };

/**
 * The stored secret `value` is a copy of (the whole value, or a word of it of 8 or more characters), which `user`
 * doesn't own, or undefined: no stored secret holds it, or one `user` owns does. `{ error }` when the stored
 * secrets can't be read, so the value can't be checked.
 */
export function crossOwnerSecretCopy(dataDir: string, user: SecretOwner, value: string, skip: readonly string[] = []): CrossOwnerCopy | { error: string } | undefined {
  if (NOT_A_COPY.has(value.trim())) return undefined;
  const index = storedSecretValueIndex(dataDir, skip);
  if (index.error) return { error: index.error };
  const holders = new Set<string>();
  for (const part of credentialCandidates(value)) for (const name of index.names.get(part) ?? []) holders.add(name);
  if (holders.size === 0) return undefined;
  const { records } = readSecretOwnerRecords(dataDir);
  const sorted = [...holders].sort();
  if (sorted.some((name) => sameSecretOwner(storedSecretOwner(dataDir, name, records), user))) return undefined;
  const owner = storedSecretOwner(dataDir, sorted[0]!, records);
  return { name: sorted[0]!, ...(owner ? { owner } : {}) };
}

/** The refusal for a value that is another owner's stored secret: the field, the secret's name and owner, the rule and the fix. Never the value. */
export function crossOwnerCopyMessage(description: string, user: SecretOwner, copy: CrossOwnerCopy | { error: string }): string {
  if ("error" in copy) return `${description} isn't used: ${copy.error}, so the stored secret ownership rule can't be checked. Fix: make the stored secrets readable by the gateway, or remove the one that can't be read`;
  const whose = copy.owner ? `belongs to ${describeSecretOwner(copy.owner)}` : "has no owner";
  return `${description} holds a copy of the stored secret ${copy.name}, which ${whose}, so it isn't used: ${STORED_SECRET_OWNER_RULE}. Fix: ${secretOwnerFix(user)}`;
}

/** A provider value that is another owner's stored secret: where it is and which secret (by name). */
export type CrossOwnerSecretEntry = Omit<LiteralProviderValue, "text"> & { copy: CrossOwnerCopy };

/**
 * The provider key, header and stored env values in these Pi agent directories that are copies of a stored
 * secret the provider doesn't own (crossOwnerSecretCopy). `storeError`: the stored secrets can't be read, so no
 * value could be checked (`unchecked` lists the values' places). `unreadableFiles`: a models.json or auth.json
 * that can't be read, so its values couldn't be listed. With `providerId`, only that provider's.
 */
export function findCrossOwnerSecretCopies(
  agentDirs: string[],
  dataDir: string,
  options: { providerId?: string; skip?: readonly string[] } = {},
): { entries: CrossOwnerSecretEntry[]; storeError?: string; unchecked: Array<Omit<LiteralProviderValue, "text">>; unreadableFiles: string[] } {
  const listed = literalProviderValues(agentDirs, options.providerId === undefined ? {} : { providerId: options.providerId });
  const unreadableFiles = listed.unreadable.map((entry) => `${entry.file} in ${entry.dir}`);
  // The store is read first, whether or not there is a value to look up: one that can't be read is said so.
  const store = storedSecretValueIndex(dataDir, options.skip ?? []);
  const entries: CrossOwnerSecretEntry[] = [];
  const unchecked: Array<Omit<LiteralProviderValue, "text">> = [];
  for (const { text, ...where } of listed.values) {
    if (store.error) {
      if (!NOT_A_COPY.has(text)) unchecked.push(where);
      continue;
    }
    const copy = crossOwnerSecretCopy(dataDir, { kind: "provider", id: where.providerId }, text, options.skip ?? []);
    if (!copy) continue;
    if ("error" in copy) {
      unchecked.push(where);
      continue;
    }
    entries.push({ ...where, copy });
  }
  return { entries, ...(store.error ? { storeError: store.error } : {}), unchecked, unreadableFiles };
}

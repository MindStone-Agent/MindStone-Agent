/**
 * The outbound guard: the stored secret ownership rule's one network sink. Every request this process sends goes
 * through it, whichever client builds it and wherever that client took its address from, so where a stored secret
 * may go is decided here, on the request as it is about to leave, not predicted from settings:
 *
 * - the undici global dispatcher: `fetch` (Pi's OpenAI, Anthropic, Google and Mistral clients, the MCP client, the
 *   connectors, web search, embeddings), its redirects, `EventSource`, and the WebSocket handshake; a `fetch` given
 *   its own `dispatcher` is checked too, through a proxy it can't name only when nothing stored is in it;
 * - `http.request`/`get` and `https.request`/`get`, and every `ClientRequest` (node-fetch, the AWS SDK's HTTP/1
 *   handler, the proxy agents, a WebSocket handshake by the `ws` library), with the proxy an agent names;
 * - `http2.connect` (the AWS SDK's default for Bedrock);
 * - a message sent on the global WebSocket (Discord's identify, for one).
 *
 * A request whose URL (path and query), headers (an `Authorization: Basic` token decoded) or body holds a stored
 * secret's value (as is, percent-encoded, form-encoded as URLSearchParams writes it or as the AWS SDK's query protocol
 * writes it, JSON-escaped or base64, also inside a longer base64 text; the URL is also matched decoded) may go only to
 * the address that
 * secret was entered for: a provider's, an MCP server's or the web search key's bound address (`default:<id>`: Pi's
 * built-in addresses for that provider), a connector's pinned service, or Synapse's bound address. Through a proxy,
 * the proxy must be allowed too. Anything else is refused before any of the request is written, with the rule and
 * the fix, and the gateway logs the secret's name, never its value. A request the guard can't check (its URL doesn't
 * parse, its body is too large or of a kind it can't read) is refused. A stored secret whose file can't be read, or a
 * secrets folder that can't be listed, refuses nothing by itself: every value that can be read is matched, and a value
 * read before stays matched (in memory) for the life of the process, whatever its file is called since. While the owner records can't be read, a request
 * that carries a stored value is refused (where it may go isn't known) and a request that carries none still goes.
 *
 * What it doesn't see: a child process (it is bound at spawn: its command and arguments); a raw socket opened with
 * `net`/`tls` outside these clients; frames on a `ws` WebSocket after its handshake; a global dispatcher installed
 * after this guard (only Pi's own entry points install one, not the gateway); a value derived from a secret rather
 * than the secret (a request signature); a stored value shorter than 8 characters (and, inside a longer base64 text,
 * one shorter than 12); an encoding the gateway's and Pi's clients don't use (a value encoded twice, a body encoded
 * with `+` for a space by code other than ours, a compressed body, a value enciphered by the sender, a FormData string
 * part whose line breaks are rewritten); and, used by no gateway or Pi code
 * today, a method called on the global dispatcher itself, undici's `query` dispatch option, HTTP/2 trailers, and a
 * `createConnection` given to a request or set on an agent instance.
 */

import http from "node:http";
import https from "node:https";
import http2 from "node:http2";
import { createRequire, syncBuiltinESMExports } from "node:module";
import { existsSync, readdirSync, readFileSync, statSync } from "node:fs";
import { join, resolve } from "node:path";
import {
  STORED_SECRET_OWNER_RULE,
  describeSecretOwner,
  gatewayCredentialFiles,
  loadMindStoneConfigKeepingLast,
  readSecretRecords,
  resolveConfigPath,
  runtimePathsFromEnv,
  secretOwnerFix,
  secretOwnerFromName,
  secretOwnerRecordsPath,
  secretOwnerText,
  shownInMessage,
  storedSecretValueIndex,
  type SecretOwner,
} from "@mindstone-agent/core";
import { CONNECTOR_ALTERNATE_ENDPOINTS, CONNECTOR_ENDPOINTS, CONNECTOR_STUB_ENV, connectorExtraEndpoints } from "./connectors/endpoints.js";
import { TEAMS_STUB_ENV } from "./connectors/teams.js";

/** The largest request body the guard reads to check; a larger one is refused. */
export const EGRESS_MAX_BODY_BYTES = 64 * 1024 * 1024;
/** A stored value shorter than this isn't matched (it would match ordinary text). */
export const EGRESS_MIN_VALUE_LENGTH = 8;

const INSTALLED = Symbol.for("mindstone.egressGuard");
const GUARDED = Symbol.for("mindstone.egressGuarded");
const TARGET = Symbol("mindstone.egressTarget");
const HELD = Symbol("mindstone.egressBody");
const REFUSED = Symbol("mindstone.egressRefused");

/** The error a refused request fails with: the rule and the fix, never a value. */
export class EgressRefusedError extends Error {
  readonly code = "MINDSTONE_EGRESS_REFUSED";
  constructor(message: string) {
    super(message);
    this.name = "EgressRefusedError";
  }
}

type Allow = { origin: string } | { hostSuffix: string; protocol: string } | { loopback: true };
type Entry = { names: string[]; owners: SecretOwner[]; value: string; needles: string[]; allows: Allow[]; unchecked?: string };
export type EgressRequest = { url: URL; headers: Array<[string, string]>; body?: Buffer; proxy?: URL | "unknown"; via: string };

/** The origin a URL's request goes to, as stored addresses are written: scheme (ws as http, wss as https), lower-cased host, port. */
export function requestOrigin(url: URL): string {
  const protocol = url.protocol === "ws:" ? "http:" : url.protocol === "wss:" ? "https:" : url.protocol;
  const port = url.port || (protocol === "https:" ? "443" : protocol === "http:" ? "80" : "");
  return `${protocol}//${url.hostname.toLowerCase().replace(/\.$/, "")}:${port}`;
}

const LOOPBACK = new Set(["127.0.0.1", "localhost", "[::1]"]);

function allows(rule: Allow, url: URL): boolean {
  if ("origin" in rule) return requestOrigin(url) === rule.origin;
  if ("loopback" in rule) return LOOPBACK.has(url.hostname.toLowerCase());
  const host = url.hostname.toLowerCase();
  const protocol = url.protocol === "wss:" ? "https:" : url.protocol;
  return protocol === rule.protocol && (host === rule.hostSuffix || host.endsWith(`.${rule.hostSuffix}`));
}

function own<T>(table: Readonly<Record<string, T>>, key: string): T | undefined {
  return Object.hasOwn(table, key) ? table[key] : undefined;
}

function originRule(text: string): Allow | undefined {
  try {
    return { origin: requestOrigin(new URL(text)) };
  } catch {
    return undefined;
  }
}

let catalog: Map<string, Set<string>> | undefined;

/** Pi's built-in addresses, by provider (its catalog in vendor/pi): where `default:<id>` sends. */
function catalogOrigins(providerId: string): Set<string> {
  if (!catalog) {
    catalog = new Map();
    const dir = join(resolve(process.env.MINDSTONE_AGENT_ROOT ?? process.cwd()), "vendor/pi/packages/ai/dist/providers/data");
    try {
      for (const file of readdirSync(dir).filter((name) => name.endsWith(".json"))) {
        const data = JSON.parse(readFileSync(join(dir, file), "utf-8")) as Record<string, Record<string, { provider?: unknown; baseUrl?: unknown }>>;
        for (const models of Object.values(data)) {
          for (const model of Object.values(models)) {
            if (typeof model.provider !== "string" || typeof model.baseUrl !== "string" || model.baseUrl.includes("{")) continue;
            const rule = originRule(model.baseUrl);
            if (!rule || !("origin" in rule)) continue;
            const set = catalog.get(model.provider) ?? new Set<string>();
            set.add(rule.origin);
            catalog.set(model.provider, set);
          }
        }
      }
    } catch {
      // No catalog: a `default:<id>` binding allows nothing.
    }
  }
  return catalog.get(providerId) ?? new Set();
}

/** Where a connector's own token may go: its pinned service endpoints (and Synapse's bound address). */
function connectorAllows(connectorId: string, address: string | undefined): Allow[] {
  const out: Allow[] = [];
  const add = (text: string) => {
    const rule = originRule(text);
    if (rule) out.push(rule);
  };
  if (connectorId === "synapse") {
    if (address) out.push({ origin: address });
    return out;
  }
  for (const url of Object.values(own(CONNECTOR_ENDPOINTS, connectorId) ?? {})) add(url);
  for (const list of Object.values(own(CONNECTOR_ALTERNATE_ENDPOINTS, connectorId) ?? {})) for (const url of list) add(url);
  for (const entry of connectorExtraEndpoints().allowed) if (entry.connectorId === connectorId) out.push({ origin: requestOrigin(entry.url) });
  // Discord's gateway (a WebSocket on discord.gg) receives the token in its identify message; Teams' client secret
  // goes to Microsoft Entra's token endpoint.
  if (connectorId === "discord") out.push({ hostSuffix: "discord.gg", protocol: "https:" });
  if (connectorId === "teams") add("https://login.microsoftonline.com");
  if (process.env[CONNECTOR_STUB_ENV] === "1" || (connectorId === "teams" && process.env[TEAMS_STUB_ENV] === "1")) out.push({ loopback: true });
  return out;
}

function allowsFor(owner: SecretOwner | undefined, address: string | undefined): Allow[] {
  if (!owner) return [];
  if (owner.kind === "connector") return connectorAllows(owner.id, address);
  if (!address) return [];
  if (/^https?:\/\//.test(address)) return [{ origin: address }];
  if (address.startsWith("default:")) return [...catalogOrigins(address.slice("default:".length))].map((origin) => ({ origin }));
  return [];
}

function base64(text: string): string {
  return Buffer.from(text, "utf-8").toString("base64");
}

/**
 * The forms a value travels in, one for each encoder the gateway and Pi use: as is (raw headers, FormData file
 * parts), percent-encoded (encodeURIComponent), form-encoded as URLSearchParams writes it (application/x-www-form-urlencoded,
 * which also encodes `~ ! ' ( )` and writes a space as `+`), as the AWS SDK's query protocol writes it (encodeURIComponent
 * with `! ' ( ) *` also encoded), JSON-escaped (JSON.stringify), and base64 (alone, as `value:`, base64url, and inside a
 * longer base64 or base64url text at each of the three byte alignments, as the Gmail reply's whole message is sent).
 */
export function egressNeedles(value: string): string[] {
  const encoded = encodeURIComponent(value);
  const forms = new Set([value, encoded, JSON.stringify(value).slice(1, -1), base64(value), base64(`${value}:`), base64(value).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "")]);
  forms.add(new URLSearchParams([["k", value]]).toString().slice(2));
  forms.add(encoded.replace(/[!'()*]/g, (char) => `%${char.charCodeAt(0).toString(16).toUpperCase()}`));
  // Inside a longer base64 text (a Gmail reply's raw MIME is base64url): the characters the value alone determines, at
  // each of the three byte alignments, as gateway-credentials.ts's base64Forms does for the gateway's own credentials.
  for (let shift = 0; shift < 3; shift += 1) {
    const whole = Buffer.from("\0".repeat(shift) + value, "utf-8").toString("base64");
    const core = whole.slice(Math.ceil((shift * 4) / 3), whole.length - 4);
    if (core.length >= 12) forms.add(core).add(core.replace(/\+/g, "-").replace(/\//g, "_"));
  }
  return [...forms].filter((form) => form.length >= EGRESS_MIN_VALUE_LENGTH);
}

let built: { index: object; key: string; entries: Entry[] } | undefined;
/**
 * Every value this process has matched, by value: kept for the life of the process, in memory only (never written
 * anywhere), whatever its file is called now or whether it can still be read, with where it could go when last read.
 */
const everMatched = new Map<string, Entry>();
const sinkRefusals = new Map<string, string>();

let skipCache: { stamp: string; files: string[] } | undefined;

/** The gateway's own credential files (never a stored secret's): read from its config, kept while the config is unchanged. */
function skippedFiles(): string[] {
  const configPath = resolveConfigPath(process.env, runtimePathsFromEnv());
  let stamp = "-";
  try {
    const stat = statSync(configPath);
    stamp = `${stat.ino}:${stat.mtimeMs}:${stat.size}`;
  } catch {
    // no config: nothing set
  }
  if (skipCache?.stamp !== stamp) {
    let files: string[] = [];
    try {
      // The gateway's last-good reader, as every gateway decision reads the config.
      files = gatewayCredentialFiles(existsSync(configPath) ? loadMindStoneConfigKeepingLast(configPath).config : undefined, configPath);
    } catch {
      files = [];
    }
    skipCache = { stamp, files };
  }
  const sandbox = process.env.MINDSTONE_SANDBOX_TOKEN_FILE?.trim();
  return sandbox ? [...skipCache.files, sandbox] : skipCache.files;
}

/** The stored secrets as the guard matches them: each value, its names and owners, its forms and where it may go. */
function entriesNow(): Entry[] | { error: string } {
  const dataDir = runtimePathsFromEnv().dataDir;
  // Per secret: a stored secret whose file can't be read, or a folder that can't be listed, leaves every other value
  // matched (and the values read before, kept in memory); only the settings that use it are held back, elsewhere.
  const index = storedSecretValueIndex(dataDir, skippedFiles());
  // Per value too when the owner records can't be read: a request that carries a stored value is refused (where it
  // may go isn't known), and a request that carries none still goes.
  const read = readSecretRecords(dataDir);
  // The value index is a new object whenever a stored secret changes; the records and the connector settings are compared as text.
  const key = JSON.stringify([read.error ?? "", [...read.records], process.env[CONNECTOR_STUB_ENV] ?? "", process.env[TEAMS_STUB_ENV] ?? "", process.env.MINDSTONE_CONNECTOR_EXTRA_HOSTS ?? ""]);
  if (built && built.index === index && built.key === key) return built.entries;
  const entries: Entry[] = [];
  for (const [value, names] of index.names) {
    if (value.length < EGRESS_MIN_VALUE_LENGTH) continue;
    const owners: SecretOwner[] = [];
    const rules: Allow[] = [];
    for (const name of names) {
      const record = read.records.get(name);
      const owner = record?.owner ?? secretOwnerFromName(name);
      if (owner) owners.push(owner);
      rules.push(...allowsFor(owner, record?.address));
    }
    entries.push({ names, owners, value, needles: egressNeedles(value), allows: read.error ? [] : rules, ...(read.error ? { unchecked: read.error } : {}) });
  }
  // A value read before stays matched even when its file was renamed, re-linked or removed since: with where it could
  // go when it was last read (nowhere while the owner records can't be read).
  if (!read.error) for (const entry of entries) everMatched.set(entry.value, entry);
  for (const [value, kept] of everMatched) if (!index.names.has(value)) entries.push(read.error ? { ...kept, allows: [], unchecked: read.error } : kept);
  if (built) sinkRefusals.clear();
  built = { index, key, entries };
  return entries;
}

function decoded(text: string): string {
  try {
    return decodeURIComponent(text.replace(/\+/g, " "));
  } catch {
    return text;
  }
}

function carries(entry: Entry, urlText: string, urlDecoded: string, headers: Array<[string, string]>, bodyText: string | undefined): boolean {
  if (entry.needles.some((needle) => urlText.includes(needle)) || urlDecoded.includes(entry.value)) return true;
  for (const [, value] of headers) {
    if (entry.needles.some((needle) => value.includes(needle))) return true;
    const basic = /^\s*basic\s+([A-Za-z0-9+/=_-]+)\s*$/i.exec(value);
    if (basic && Buffer.from(basic[1]!, "base64").toString("utf-8").includes(entry.value)) return true;
  }
  return bodyText !== undefined && entry.needles.some((needle) => bodyText.includes(needle));
}

/**
 * Why this request may not leave, or undefined: it holds a stored secret that may not go to its address (or through
 * its proxy), or it can't be checked. The text names the secret and the address, never a value.
 */
export function egressRefusal(request: EgressRequest): string | undefined {
  const entries = entriesNow();
  if (!Array.isArray(entries)) return `the gateway couldn't read its stored secrets (${entries.error}), so it sends nothing until it can: ${STORED_SECRET_OWNER_RULE}. Fix: make the stored secrets' owner records readable by the gateway`;
  if (request.body && request.body.length > EGRESS_MAX_BODY_BYTES) return `a request body over ${EGRESS_MAX_BODY_BYTES} bytes can't be checked for stored secrets, so it isn't sent: ${STORED_SECRET_OWNER_RULE}`;
  const urlText = `${request.url.username}:${request.url.password}@${request.url.pathname}${request.url.search}`;
  const urlDecoded = decoded(urlText);
  const bodyText = request.body?.toString("utf-8");
  const origin = requestOrigin(request.url);
  for (const entry of entries) {
    if (!carries(entry, urlText, urlDecoded, request.headers, bodyText)) continue;
    const targetAllowed = entry.allows.some((rule) => allows(rule, request.url));
    const proxyAllowed = request.proxy === undefined || (request.proxy !== "unknown" && entry.allows.some((rule) => allows(rule, request.proxy as URL)));
    if (targetAllowed && proxyAllowed) continue;
    const name = shownInMessage(entry.names[0]!, 64);
    const owner = entry.owners[0];
    const through = request.proxy === undefined ? "" : request.proxy === "unknown" ? " through a proxy the gateway can't check" : ` through ${shownInMessage(requestOrigin(request.proxy))}`;
    const where = targetAllowed && !proxyAllowed ? `the proxy${through.replace(" through", "")}` : `${shownInMessage(origin)}${through}`;
    const fix = entry.unchecked ? `make ${secretOwnerRecordsPath(runtimePathsFromEnv().dataDir)} readable by the gateway` : owner ? secretOwnerFix(owner) : "store it again with its owner, and register its user at the address it is for";
    const why = entry.unchecked ? `, because ${entry.unchecked}, so where it may go can't be checked` : "";
    const message = `the gateway refused to send the stored secret ${name}${owner ? ` (${describeSecretOwner(owner)}'s)` : " (it has no owner)"} to ${where}${why}: ${STORED_SECRET_OWNER_RULE}. Fix: ${fix}`;
    for (const each of entry.owners) sinkRefusals.set(secretOwnerText(each), message);
    console.warn(`[mindstone] outbound request refused (${request.via}): the stored secret ${entry.names.map((each) => shownInMessage(each, 64)).join(", ")} to ${shownInMessage(origin)}${through}`);
    return message;
  }
  return undefined;
}

/** The last refusal at the network for an owner (`provider:<id>`), shown by /admin/models until the stored secrets or their records change. */
export function sinkRefusalFor(owner: string): string | undefined {
  return sinkRefusals.get(owner);
}

/** Forget the refusals seen at the network: called when the gateway writes models.json or auth.json. */
export function clearSinkRefusals(): void {
  sinkRefusals.clear();
}

function refusedFailClosed(what: string): string {
  console.warn(`[mindstone] outbound request refused: ${what}`);
  return `${what}, so it isn't sent: ${STORED_SECRET_OWNER_RULE}`;
}

function headerPairs(raw: unknown): Array<[string, string]> {
  const out: Array<[string, string]> = [];
  if (raw === null || raw === undefined) return out;
  if (Array.isArray(raw)) {
    if (raw.length > 0 && Array.isArray(raw[0])) {
      for (const pair of raw as unknown[][]) out.push([String(pair[0]), String(pair[1])]);
    } else {
      for (let index = 0; index + 1 < raw.length; index += 2) out.push([String(raw[index]), String(raw[index + 1])]);
    }
    return out;
  }
  if (typeof (raw as { [Symbol.iterator]?: unknown })[Symbol.iterator] === "function" && typeof raw !== "string") {
    for (const pair of raw as Iterable<[unknown, unknown]>) out.push([String(pair[0]), String(pair[1])]);
    return out;
  }
  for (const [name, value] of Object.entries(raw as Record<string, unknown>)) {
    if (Array.isArray(value)) for (const each of value) out.push([name, String(each)]);
    else if (value !== undefined) out.push([name, String(value)]);
  }
  return out;
}

function toBuffer(chunk: unknown, encoding?: unknown): Buffer {
  if (Buffer.isBuffer(chunk)) return chunk;
  if (typeof chunk === "string") return Buffer.from(chunk, typeof encoding === "string" ? (encoding as BufferEncoding) : "utf-8");
  if (chunk instanceof Uint8Array) return Buffer.from(chunk.buffer, chunk.byteOffset, chunk.byteLength);
  if (chunk instanceof ArrayBuffer) return Buffer.from(chunk);
  throw new EgressRefusedError(refusedFailClosed("a request body of a kind the gateway can't check"));
}

// ---------------------------------------------------------------- undici (fetch, EventSource, WebSocket handshake)

type UndiciHandler = { onError?: (error: Error) => void; onResponseError?: (controller: unknown, error: Error) => void };
type UndiciOptions = { origin?: unknown; path?: unknown; headers?: unknown; body?: unknown };

function failHandler(handler: UndiciHandler, message: string): true {
  const error = new EgressRefusedError(message);
  queueMicrotask(() => {
    if (typeof handler.onError === "function") handler.onError(error);
    else handler.onResponseError?.(undefined, error);
  });
  return true;
}

function dispatchGuarded(target: { dispatch: (options: UndiciOptions, handler: UndiciHandler) => boolean }, options: UndiciOptions, handler: UndiciHandler, proxy: "unknown" | undefined): boolean {
  try {
    let url: URL;
    try {
      url = new URL(String(options.path ?? "/"), String(options.origin));
    } catch {
      return failHandler(handler, refusedFailClosed("a request whose address doesn't parse can't be checked for stored secrets"));
    }
    const headers = headerPairs(options.headers);
    const body = options.body;
    if (body === null || body === undefined || typeof body === "string" || body instanceof Uint8Array) {
      const refusal = egressRefusal({ url, headers, ...(body === null || body === undefined ? {} : { body: toBuffer(body) }), ...(proxy ? { proxy } : {}), via: "fetch" });
      return refusal ? failHandler(handler, refusal) : target.dispatch(options, handler);
    }
    const iterable = body as { [Symbol.asyncIterator]?: () => AsyncIterator<unknown> };
    if (typeof iterable[Symbol.asyncIterator] !== "function") return failHandler(handler, refusedFailClosed("a request body of a kind the gateway can't check"));
    void (async () => {
      const chunks: Buffer[] = [];
      let size = 0;
      for await (const chunk of body as AsyncIterable<unknown>) {
        const buffer = toBuffer(chunk);
        size += buffer.length;
        if (size > EGRESS_MAX_BODY_BYTES) return failHandler(handler, refusedFailClosed(`a request body over ${EGRESS_MAX_BODY_BYTES} bytes can't be checked for stored secrets`));
        chunks.push(buffer);
      }
      const whole = Buffer.concat(chunks);
      const refusal = egressRefusal({ url, headers, body: whole, ...(proxy ? { proxy } : {}), via: "fetch" });
      if (refusal) return failHandler(handler, refusal);
      return target.dispatch({ ...options, body: whole }, handler);
    })().catch((error: unknown) => failHandler(handler, refusedFailClosed(`the gateway couldn't check a request for stored secrets (${error instanceof Error ? error.message : String(error)})`)));
    return true;
  } catch (error) {
    return failHandler(handler, refusedFailClosed(`the gateway couldn't check a request for stored secrets (${error instanceof Error ? error.message : String(error)})`));
  }
}

function guardDispatcher<T extends object>(dispatcher: T, proxy: "unknown" | undefined): T {
  if ((dispatcher as { [GUARDED]?: boolean })[GUARDED]) return dispatcher;
  return new Proxy(dispatcher, {
    get(target, property) {
      if (property === GUARDED) return true;
      if (property === "dispatch") return (options: UndiciOptions, handler: UndiciHandler) => dispatchGuarded(target as never, options, handler, proxy);
      const value = Reflect.get(target, property);
      return typeof value === "function" ? value.bind(target) : value;
    },
  });
}

const PLAIN_DISPATCHERS = new Set(["Agent", "Pool", "Client"]);

// Node's fetch reads the first; the undici package (Pi's settings load it) keeps its own in the second and, when it
// loads, puts a wrapper of its own agent in the first.
const DISPATCHER_SYMBOLS = [Symbol.for("undici.globalDispatcher.1"), Symbol.for("undici.globalDispatcher.2")];

/** Guard the global dispatchers as they are now: one set after the guard was installed is guarded before it is used. */
function guardGlobalDispatchers(): void {
  const holder = globalThis as unknown as Record<symbol, object | undefined>;
  for (const symbol of DISPATCHER_SYMBOLS) {
    const current = holder[symbol];
    if (current && !(current as { [GUARDED]?: boolean })[GUARDED]) holder[symbol] = guardDispatcher(current, undefined);
  }
}

function installUndici(): void {
  // Node loads its fetch (and sets its global dispatcher) the first time one of its classes is read. Pi's undici
  // package is loaded now, not when Pi's settings first import it: loading it replaces Node's global dispatcher.
  void globalThis.Headers;
  try {
    createRequire(join(resolve(process.env.MINDSTONE_AGENT_ROOT ?? process.cwd()), "vendor/pi/packages/coding-agent/package.json"))("undici");
  } catch {
    // No Pi base here (a test, the CLI without one): nothing to load.
  }
  guardGlobalDispatchers();
  const original = globalThis.fetch;
  const guardedFetch = ((input: string | URL | Request, init?: RequestInit & { dispatcher?: object }) => {
    guardGlobalDispatchers();
    if (init?.dispatcher && !(init.dispatcher as { [GUARDED]?: boolean })[GUARDED]) {
      const name = (init.dispatcher as { constructor?: { name?: string } }).constructor?.name ?? "";
      init = { ...init, dispatcher: guardDispatcher(init.dispatcher, PLAIN_DISPATCHERS.has(name) ? undefined : "unknown") };
    }
    return original(input, init);
  }) as typeof fetch;
  globalThis.fetch = guardedFetch;
  // A WebSocket's handshake and an EventSource's requests use the global dispatcher without going through fetch.
  for (const key of ["WebSocket", "EventSource"] as const) {
    const Original = (globalThis as unknown as Record<string, (new (...args: unknown[]) => object) | undefined>)[key];
    if (typeof Original !== "function") continue;
    const Guarded: new (...args: unknown[]) => object = new Proxy(Original, {
      construct(target, args, newTarget): object {
        guardGlobalDispatchers();
        return Reflect.construct(target, args, newTarget === Guarded ? target : newTarget);
      },
    });
    (globalThis as unknown as Record<string, unknown>)[key] = Guarded;
  }
}

// ---------------------------------------------------------------- http and https (ClientRequest)

type RequestTarget = { url: URL; proxy?: URL | "unknown" };

function proxyOfAgent(agent: unknown): URL | "unknown" | undefined {
  if (!agent || agent === http.globalAgent || agent === https.globalAgent) return undefined;
  const named = (agent as { proxy?: unknown }).proxy;
  if (named !== undefined && named !== null) {
    try {
      return new URL(String(named));
    } catch {
      return "unknown";
    }
  }
  // Node's own agents connect straight to the target; any other agent may connect somewhere else.
  const prototype = Object.getPrototypeOf(agent);
  return prototype === http.Agent.prototype || prototype === https.Agent.prototype ? undefined : "unknown";
}

type HeldRequest = http.ClientRequest & { [TARGET]?: RequestTarget; [HELD]?: { chunks: Buffer[]; size: number }; [REFUSED]?: boolean };

function requestRefusal(request: HeldRequest, body: Buffer | undefined): string | undefined {
  try {
    // No agent queued it (a custom createConnection): its port isn't known, so a stored secret in it matches no address.
    const target = request[TARGET] ?? { url: new URL(`${request.protocol || "http:"}//${request.host}:0`), proxy: "unknown" as const };
    // A path that is a whole URL is a request sent through a forward proxy: that URL is where it goes, and the
    // address connected to (when it is another) is the proxy.
    const absolute = /^[a-z][a-z0-9+.-]*:\/\//i.test(request.path);
    const url = absolute ? new URL(request.path) : new URL(request.path, target.url);
    const proxy = target.proxy ?? (absolute && requestOrigin(url) !== requestOrigin(target.url) ? target.url : undefined);
    const headers = headerPairs(request.getHeaders() as Record<string, unknown>);
    return egressRefusal({ url, headers, ...(body ? { body } : {}), ...(proxy ? { proxy } : {}), via: "http" });
  } catch (error) {
    return refusedFailClosed(`the gateway couldn't check a request for stored secrets (${error instanceof Error ? error.message : String(error)})`);
  }
}

function refuseRequest(request: HeldRequest, message: string): void {
  request[REFUSED] = true;
  process.nextTick(() => {
    const error = new EgressRefusedError(message);
    const connected = Boolean(request.socket);
    request.destroy(error);
    // A request refused before it was given a connection reports its error itself (Node does so only with a socket).
    if (!connected) {
      request.emit("error", error);
      request.emit("close");
    }
  });
}

function installHttp(): void {
  const prototype = http.ClientRequest.prototype as unknown as Record<string, (...args: unknown[]) => unknown>;
  const originalEnd = prototype.end!;
  const originalFlush = prototype.flushHeaders!;
  // Nothing of a request is written until it ends: its body is held, checked with its headers and address, then sent.
  prototype.write = function write(this: HeldRequest, chunk: unknown, encoding?: unknown, callback?: unknown) {
    if (this[REFUSED]) return false;
    const done = typeof encoding === "function" ? encoding : callback;
    let buffer: Buffer;
    try {
      buffer = toBuffer(chunk, typeof encoding === "string" ? encoding : undefined);
    } catch (error) {
      refuseRequest(this, error instanceof Error ? error.message : String(error));
      return false;
    }
    const held = (this[HELD] ??= { chunks: [], size: 0 });
    held.chunks.push(buffer);
    held.size += buffer.length;
    if (held.size > EGRESS_MAX_BODY_BYTES) {
      refuseRequest(this, refusedFailClosed(`a request body over ${EGRESS_MAX_BODY_BYTES} bytes can't be checked for stored secrets`));
      return false;
    }
    if (typeof done === "function") process.nextTick(done as () => void);
    return true;
  };
  prototype.end = function end(this: HeldRequest, chunk?: unknown, encoding?: unknown, callback?: unknown) {
    if (this[REFUSED]) return this;
    let done: unknown = callback;
    if (typeof chunk === "function") {
      done = chunk;
      chunk = undefined;
    } else if (typeof encoding === "function") {
      done = encoding;
      encoding = undefined;
    }
    if (chunk !== undefined && chunk !== null) {
      const accepted = prototype.write!.call(this, chunk, encoding);
      if (accepted === false && this[REFUSED]) return this;
    }
    if (!this[TARGET] && pendingTarget) this[TARGET] = pendingTarget;
    const body = this[HELD] ? Buffer.concat(this[HELD]!.chunks) : undefined;
    const refusal = requestRefusal(this, body);
    if (refusal) {
      refuseRequest(this, refusal);
      return this;
    }
    // Sent as one body, as end(body) sends it (with its length, not chunked), whatever writes made it up.
    if (body && body.length > 0) return typeof done === "function" ? originalEnd.call(this, body, done) : originalEnd.call(this, body);
    return typeof done === "function" ? originalEnd.call(this, done) : originalEnd.call(this);
  };
  prototype.flushHeaders = function flushHeaders(this: HeldRequest) {
    if (this[REFUSED]) return;
    if (!this[TARGET] && pendingTarget) this[TARGET] = pendingTarget;
    const refusal = requestRefusal(this, undefined);
    if (refusal) {
      refuseRequest(this, refusal);
      return;
    }
    return originalFlush.call(this);
  };
  // Where each request connects, taken when its agent queues it (every ClientRequest with an agent, whoever built it):
  // its host and port as given, and the proxy the agent names.
  const agentPrototype = http.Agent.prototype as unknown as { addRequest: (this: unknown, request: HeldRequest, options: Record<string, unknown>) => unknown };
  const originalAddRequest = agentPrototype.addRequest;
  agentPrototype.addRequest = function addRequest(this: unknown, request: HeldRequest, options: Record<string, unknown>) {
    try {
      const protocol = typeof options.protocol === "string" ? options.protocol : request.protocol || "http:";
      const hostname = typeof options.host === "string" ? options.host : typeof options.hostname === "string" ? options.hostname : "";
      const host = hostname.includes(":") && !hostname.startsWith("[") ? `[${hostname}]` : hostname;
      const proxy = proxyOfAgent(this);
      request[TARGET] = { url: new URL(`${protocol}//${host}:${String(options.port ?? "")}`), ...(proxy ? { proxy } : {}) };
    } catch {
      // Left to requestRefusal: a request that carries a stored secret with no known target is refused.
    }
    // Its address and headers are known now, before it connects (to a proxy too): one that may not go isn't connected.
    const early = requestRefusal(request, undefined);
    if (early) {
      refuseRequest(request, early);
      return undefined;
    }
    return originalAddRequest.call(this, request, options);
  };
  // A request with no agent (its own createConnection, as the ws library makes) is never queued: its target is taken
  // from the call's arguments while http(s).request or .get runs. Whatever those were wrapped with before still runs.
  for (const [module, defaultProtocol] of [[http, "http:"], [https, "https:"]] as const) {
    for (const key of ["request", "get"] as const) {
      const original = module[key] as unknown as (...args: unknown[]) => HeldRequest;
      (module as unknown as Record<string, unknown>)[key] = function guardedRequest(this: unknown, ...args: unknown[]) {
        const previous = pendingTarget;
        pendingTarget = directTarget(args, defaultProtocol);
        try {
          const created = original.apply(this, args);
          if (created && typeof created === "object" && !created[TARGET] && pendingTarget) created[TARGET] = pendingTarget;
          return created;
        } finally {
          pendingTarget = previous;
        }
      };
    }
  }
}

let pendingTarget: RequestTarget | undefined;

function directTarget(args: unknown[], defaultProtocol: string): RequestTarget | undefined {
  try {
    let url: URL | undefined;
    let options: Record<string, unknown> = {};
    if (typeof args[0] === "string") url = new URL(args[0]);
    else if (args[0] instanceof URL) url = args[0];
    else if (args[0] && typeof args[0] === "object") options = args[0] as Record<string, unknown>;
    if (url && args[1] && typeof args[1] === "object") options = args[1] as Record<string, unknown>;
    const protocol = typeof options.protocol === "string" ? options.protocol : url?.protocol ?? defaultProtocol;
    const hostname = typeof options.hostname === "string" ? options.hostname : typeof options.host === "string" ? options.host : url?.hostname ?? "localhost";
    const host = hostname.includes(":") && !hostname.startsWith("[") ? `[${hostname}]` : hostname;
    const port = options.port ?? (url?.port || undefined) ?? options.defaultPort ?? (protocol === "https:" ? 443 : 80);
    return { url: new URL(`${protocol}//${host}:${String(port)}`) };
  } catch {
    return undefined;
  }
}

// ---------------------------------------------------------------- http2

function installHttp2(): void {
  const originalConnect = http2.connect;
  (http2 as { connect: unknown }).connect = function connect(this: unknown, authority: unknown, ...rest: unknown[]) {
    const session = (originalConnect as (...input: unknown[]) => http2.ClientHttp2Session).call(this, authority, ...rest);
    let origin: URL | undefined;
    try {
      origin = new URL(authority instanceof URL ? authority.href : typeof authority === "string" ? authority : `https://${String((authority as { host?: unknown })?.host ?? "")}`);
    } catch {
      origin = undefined;
    }
    const originalRequest = session.request.bind(session);
    (session as { request: unknown }).request = function request(headers: http2.OutgoingHttpHeaders = {}, options?: http2.ClientSessionRequestOptions) {
      if (!origin) throw new EgressRefusedError(refusedFailClosed("an HTTP/2 request whose address doesn't parse can't be checked for stored secrets"));
      const path = typeof headers[":path"] === "string" ? (headers[":path"] as string) : "/";
      const url = new URL(path, origin);
      const pairs = headerPairs(Object.fromEntries(Object.entries(headers).filter(([name]) => !name.startsWith(":"))));
      const refusal = egressRefusal({ url, headers: pairs, via: "http2" });
      if (refusal) throw new EgressRefusedError(refusal);
      // The body is held until the stream ends, then checked with the headers (none of it is sent before).
      const stream = originalRequest(headers, { ...options, endStream: false });
      const chunks: Buffer[] = [];
      let size = 0;
      let refused = false;
      const write = stream.write.bind(stream);
      const end = stream.end.bind(stream);
      (stream as { write: unknown }).write = (chunk: unknown, encoding?: unknown, callback?: unknown) => {
        if (refused) return false;
        const buffer = toBuffer(chunk, typeof encoding === "string" ? encoding : undefined);
        chunks.push(buffer);
        size += buffer.length;
        if (size > EGRESS_MAX_BODY_BYTES) {
          refused = true;
          stream.destroy(new EgressRefusedError(refusedFailClosed(`a request body over ${EGRESS_MAX_BODY_BYTES} bytes can't be checked for stored secrets`)));
          return false;
        }
        const done = typeof encoding === "function" ? encoding : callback;
        if (typeof done === "function") process.nextTick(done as () => void);
        return true;
      };
      (stream as { end: unknown }).end = (chunk?: unknown, encoding?: unknown, callback?: unknown) => {
        if (refused) return stream;
        let done: unknown = callback;
        if (typeof chunk === "function") {
          done = chunk;
          chunk = undefined;
        } else if (typeof encoding === "function") {
          done = encoding;
        }
        if (chunk !== undefined && chunk !== null) chunks.push(toBuffer(chunk, typeof encoding === "string" ? encoding : undefined));
        const body = Buffer.concat(chunks);
        const bodyRefusal = egressRefusal({ url, headers: pairs, body, via: "http2" });
        if (bodyRefusal) {
          refused = true;
          stream.destroy(new EgressRefusedError(bodyRefusal));
          return stream;
        }
        if (body.length > 0) write(body);
        return typeof done === "function" ? end(done as () => void) : end();
      };
      if (options?.endStream) (stream as unknown as { end: () => void }).end();
      return stream;
    };
    return session;
  };
}

// ---------------------------------------------------------------- WebSocket messages

function installWebSocket(): void {
  const WebSocketClass = (globalThis as unknown as { WebSocket?: { prototype: Record<string, unknown> } }).WebSocket;
  const prototype = WebSocketClass?.prototype;
  if (!prototype || typeof prototype.send !== "function") return;
  const originalSend = prototype.send as (data: unknown) => void;
  prototype.send = function send(this: { url: string }, data: unknown) {
    let url: URL;
    try {
      url = new URL(this.url);
    } catch {
      throw new EgressRefusedError(refusedFailClosed("a WebSocket message whose address doesn't parse can't be checked for stored secrets"));
    }
    let body: Buffer;
    if (typeof data === "string") body = Buffer.from(data, "utf-8");
    else if (data instanceof ArrayBuffer) body = Buffer.from(data);
    else if (ArrayBuffer.isView(data)) body = Buffer.from(data.buffer, data.byteOffset, data.byteLength);
    else throw new EgressRefusedError(refusedFailClosed("a WebSocket message of a kind the gateway can't check"));
    const refusal = egressRefusal({ url, headers: [], body, via: "websocket" });
    if (refusal) throw new EgressRefusedError(refusal);
    return originalSend.call(this, data);
  };
}

/** Install the guard in this process, once: before anything here sends a request. */
export function installEgressGuard(): void {
  const holder = globalThis as unknown as Record<symbol, boolean | undefined>;
  if (holder[INSTALLED]) return;
  holder[INSTALLED] = true;
  installUndici();
  installHttp();
  installHttp2();
  installWebSocket();
  // ES module imports of node:http, node:https and node:http2 see the guarded functions too.
  syncBuiltinESMExports();
}

/**
 * Provider key sources (GHSA-95v5-rhf2-g45c).
 *
 * Certain provider `apiKey` and header values in models.json, and stored keys
 * in auth.json, are refused as key sources unless the host operator starts the
 * gateway with MINDSTONE_ALLOW_PROVIDER_KEY_SOURCES=1.
 *
 * The flag is read once, when this module loads (the gateway's start): nothing
 * the gateway does later, and nothing sent to it, changes it. No admin route
 * or config section sets it.
 */

import { existsSync, readFileSync, statSync } from "node:fs";
import { join, resolve } from "node:path";
import type { MindStoneConfig } from "../config/types.js";
import { literalConfigValueText, providerKeyEnvNames, providerKeyFix, providerKeyRule } from "./local-models.js";
import { vertexServiceAccountPath } from "./enterprise.js";

/** The host-only environment variable that allows the values this module refuses. */
export const PROVIDER_KEY_SOURCES_ENV = "MINDSTONE_ALLOW_PROVIDER_KEY_SOURCES";

const ALLOWED_AT_START = process.env[PROVIDER_KEY_SOURCES_ENV] === "1";

/** Whether the host operator started this process with MINDSTONE_ALLOW_PROVIDER_KEY_SOURCES=1. Fixed at start. */
export function providerKeySourcesAllowed(): boolean {
  return ALLOWED_AT_START;
}

/**
 * The parts of a value read from a variable that are compared with the
 * gateway's credentials: the whole value, and each word of 8 or more
 * characters ("Bearer <token>"), so a short word can't match by chance.
 */
export function credentialCandidates(value: string): string[] {
  const whole = value.trim();
  if (!whole) return [];
  return [...new Set([whole, ...whole.split(/\s+/).filter((part) => part.length >= 8)])];
}

/** No control, format (bidirectional ones included) or line/paragraph separator characters from a file reach a message, the doctor or the log. */
export function printableKeySourceText(text: string): string {
  return text.replace(/[\p{Cc}\p{Cf}\u2028\u2029]/gu, " ");
}

/** The default names gateway-auth.ts reads the gateway's token and password from. */
const DEFAULT_GATEWAY_CREDENTIAL_ENV = ["MINDSTONE_AGENT_GATEWAY_TOKEN", "MINDSTONE_AGENT_GATEWAY_PASSWORD"];

/**
 * Names of the environment variables holding the gateway's own credentials,
 * the defaults included (gateway-auth.ts reads MINDSTONE_AGENT_GATEWAY_TOKEN
 * and _PASSWORD when none is configured).
 */
export function gatewayCredentialEnvNames(config: MindStoneConfig | undefined): string[] {
  const gateway = config?.gateway as { auth?: { tokenEnv?: unknown; passwordEnv?: unknown }; admin?: { tokenEnv?: unknown } } | undefined;
  return [gateway?.auth?.tokenEnv, gateway?.auth?.passwordEnv, gateway?.admin?.tokenEnv, ...DEFAULT_GATEWAY_CREDENTIAL_ENV]
    .filter((name): name is string => typeof name === "string" && name.trim() !== "")
    .map((name) => name.trim());
}

const ENV_NAME = /^[A-Za-z_][A-Za-z0-9_]*$/;
const ENV_NAME_PREFIX = /^[A-Za-z_][A-Za-z0-9_]*/;

/**
 * The environment variable names a Pi config value reads, parsed as Pi's
 * resolve-config-value.ts does: "$$" and "$!" are escapes, "${NAME}" and
 * "$NAME" are references. A value refused for its form names none.
 */
export function configValueEnvNames(value: string): string[] {
  if (value.startsWith("!")) return [];
  const names: string[] = [];
  let index = 0;
  while (index < value.length) {
    const dollar = value.indexOf("$", index);
    if (dollar < 0) break;
    const next = value[dollar + 1];
    if (next === "$" || next === "!") {
      index = dollar + 2;
      continue;
    }
    if (next === "{") {
      const end = value.indexOf("}", dollar + 2);
      if (end < 0) {
        index = dollar + 1;
        continue;
      }
      const name = value.slice(dollar + 2, end);
      if (ENV_NAME.test(name) && !names.includes(name)) names.push(name);
      index = end + 1;
      continue;
    }
    const match = value.slice(dollar + 1).match(ENV_NAME_PREFIX);
    if (match) {
      if (!names.includes(match[0])) names.push(match[0]);
      index = dollar + 1 + match[0].length;
      continue;
    }
    index = dollar + 1;
  }
  return names;
}

/** Whether the value is refused for its form. */
export function isBangKeySource(value: string): boolean {
  return value.startsWith("!");
}

/** A provider key or header value the gateway refuses without the flag. Never carries the value. */
export type RefusedKeySource = {
  /** The Pi agent directory the file is in. */
  dir: string;
  file: "models.json" | "auth.json";
  providerId: string;
  /** The field, e.g. `API key`, `header "X-Key"`, `model "m" header "X-Key"`, `stored API key`. */
  field: string;
  /** For a model's own header: the model it applies to. */
  modelId?: string;
  /** Refused for its form, or for naming a gateway credential (the variable). */
  reason: { kind: "bang" } | { kind: "gateway_credential"; name: string };
};

type FieldValue = { providerId: string; field: string; value: unknown; modelId?: string; env?: Record<string, unknown> };

/**
 * JSON as Pi reads it: a leading byte order mark is dropped (auth.json and
 * models.json), and in models.json `//` line comments and trailing commas are
 * allowed too (model-config.ts, utils/json.ts).
 */
function parseAsPi(text: string, file: "models.json" | "auth.json"): unknown {
  const noBom = text.charCodeAt(0) === 0xfeff ? text.slice(1) : text;
  if (file === "auth.json") return JSON.parse(noBom);
  const stripped = noBom
    .replace(/"(?:\\.|[^"\\])*"|\/\/[^\n]*/g, (m) => (m[0] === '"' ? m : ""))
    .replace(/"(?:\\.|[^"\\])*"|,(\s*[}\]])/g, (m, tail: string | undefined) => tail ?? (m[0] === '"' ? m : ""));
  return JSON.parse(stripped);
}

function readJsonObject(path: string, file: "models.json" | "auth.json"): Record<string, unknown> | undefined {
  if (!existsSync(path)) return undefined;
  try {
    const parsed = parseAsPi(readFileSync(path, "utf-8"), file);
    return parsed && typeof parsed === "object" && !Array.isArray(parsed) ? (parsed as Record<string, unknown>) : undefined;
  } catch {
    return undefined;
  }
}

function asRecord(value: unknown): Record<string, unknown> | undefined {
  return value && typeof value === "object" && !Array.isArray(value) ? (value as Record<string, unknown>) : undefined;
}

function headerFields(providerId: string, headers: unknown, modelId?: string): FieldValue[] {
  const prefix = modelId === undefined ? "" : `model "${modelId}" `;
  return Object.entries(asRecord(headers) ?? {}).map(([name, value]) => ({ providerId, field: `${prefix}header "${name}"`, value, ...(modelId === undefined ? {} : { modelId }) }));
}

/**
 * Every provider key and header value Pi resolves from this agent directory's
 * models.json. A value reads a variable from the provider's stored credential
 * first, as Pi's availability check does (provider-composer.ts), so that is its env here.
 */
function modelsJsonFields(models: Record<string, unknown>, storedEnv: (providerId: string) => Record<string, unknown> | undefined): FieldValue[] {
  const fields: FieldValue[] = [];
  for (const [providerId, raw] of Object.entries(asRecord(models.providers) ?? {})) {
    const provider = asRecord(raw);
    if (!provider) continue;
    const env = storedEnv(providerId);
    const start = fields.length;
    fields.push({ providerId, field: "API key", value: provider.apiKey });
    fields.push(...headerFields(providerId, provider.headers));
    for (const model of Array.isArray(provider.models) ? provider.models : []) {
      const entry = asRecord(model);
      if (entry) fields.push(...headerFields(providerId, entry.headers, String(entry.id)));
    }
    for (const [modelId, override] of Object.entries(asRecord(provider.modelOverrides) ?? {})) {
      fields.push(...headerFields(providerId, asRecord(override)?.headers, modelId));
    }
    if (env) for (const field of fields.slice(start)) field.env = env;
  }
  return fields;
}

/** Every stored API key Pi resolves from this agent directory's auth.json. */
function authJsonFields(auth: Record<string, unknown>): FieldValue[] {
  return Object.entries(auth).flatMap(([providerId, raw]) => {
    const credential = asRecord(raw);
    return credential?.type === "api_key" ? [{ providerId, field: "stored API key", value: credential.key, env: asRecord(credential.env) }] : [];
  });
}

/**
 * The provider key and header values in these Pi agent directories (models.json
 * and auth.json) that the gateway refuses without the flag: by their form,
 * or naming a gateway credential's variable. With
 * `holdsGatewayCredential`, also a reference to another variable that holds a
 * gateway credential (the gateway passes it; the doctor reads no values).
 */
export function findRefusedKeySources(
  agentDirs: string[],
  config: MindStoneConfig | undefined,
  options: { holdsGatewayCredential?: (value: string) => boolean; env?: NodeJS.ProcessEnv; providerId?: string } = {},
): RefusedKeySource[] {
  const env = options.env ?? process.env;
  const holds = (value: string): boolean =>
    Boolean(options.holdsGatewayCredential) && credentialCandidates(value).some((part) => options.holdsGatewayCredential!(part));
  const credentialNames = new Set(gatewayCredentialEnvNames(config));
  const found: RefusedKeySource[] = [];
  for (const dir of [...new Set(agentDirs.map((entry) => resolve(entry)))]) {
    const sources: Array<[RefusedKeySource["file"], FieldValue[]]> = [];
    const auth = readJsonObject(join(dir, "auth.json"), "auth.json");
    const models = readJsonObject(join(dir, "models.json"), "models.json");
    // A stored API key's env, as Pi's check uses it.
    const storedEnv = (providerId: string) => {
      const stored = auth && Object.hasOwn(auth, providerId) ? asRecord(auth[providerId]) : undefined;
      return stored?.type === "api_key" ? asRecord(stored.env) : undefined;
    };
    if (models) sources.push(["models.json", modelsJsonFields(models, storedEnv)]);
    if (auth) sources.push(["auth.json", authJsonFields(auth)]);
    for (const [file, fields] of sources) {
      for (const { providerId, field, value, modelId, env: explicit } of fields) {
        if (options.providerId !== undefined && providerId !== options.providerId) continue;
        if (typeof value !== "string") continue;
        const where = { dir, file, providerId, field, ...(modelId === undefined ? {} : { modelId }) };
        if (isBangKeySource(value)) {
          found.push({ ...where, reason: { kind: "bang" } });
          continue;
        }
        const held = (name: string): boolean => {
          const own = explicit?.[name];
          const looked = typeof own === "string" && own ? own : env[name];
          return Boolean(looked && holds(looked.trim()));
        };
        const name = configValueEnvNames(value).find((entry) => credentialNames.has(entry) || held(entry));
        if (name) found.push({ ...where, reason: { kind: "gateway_credential", name } });
      }
    }
  }
  return found;
}

/** A stored literal provider key or header value that holds one of the gateway's own credentials. Never carries the value. */
export type StoredCredentialCopy = Pick<RefusedKeySource, "dir" | "file" | "providerId" | "field">;

/**
 * The literal provider key and header values in these Pi agent directories
 * (models.json and auth.json, as the gateway stores them) that hold one of the
 * gateway's own credentials, by `carriesGatewayCredential` (the gateway passes
 * it). The runtime policy refuses only the values it describes above, so a
 * literal stored before is still sent: the doctor reports these.
 */
export function findStoredCredentialCopies(agentDirs: string[], carriesGatewayCredential: (value: string) => boolean): StoredCredentialCopy[] {
  const found: StoredCredentialCopy[] = [];
  for (const dir of [...new Set(agentDirs.map((entry) => resolve(entry)))]) {
    const auth = readJsonObject(join(dir, "auth.json"), "auth.json");
    const models = readJsonObject(join(dir, "models.json"), "models.json");
    const sources: Array<[StoredCredentialCopy["file"], FieldValue[]]> = [];
    if (models) sources.push(["models.json", modelsJsonFields(models, () => undefined)]);
    if (auth) sources.push(["auth.json", authJsonFields(auth)]);
    for (const [file, fields] of sources) {
      for (const { providerId, field, value } of fields) {
        if (typeof value !== "string" || isBangKeySource(value) || configValueEnvNames(value).length > 0) continue;
        const text = literalConfigValueText(value).trim();
        if (text && carriesGatewayCredential(text)) found.push({ dir, file, providerId, field });
      }
    }
  }
  return found;
}

/** A literal provider key, header or stored env value, with where it is. Carries the value: used only in memory, never shown. */
export type LiteralProviderValue = Pick<RefusedKeySource, "dir" | "file" | "providerId" | "field" | "modelId"> & { text: string };

/**
 * Every literal (no variable, no command) provider key and header value in these Pi agent directories'
 * models.json and auth.json, as Pi sends it (literalConfigValueText), and every value of an auth.json
 * credential's `env`, which Pi hands to the provider as it is. `unreadable` names a file that exists but can't
 * be read or parsed, so its values couldn't be listed. With `providerId`, only that provider's. For the stored
 * secret ownership rule (secret-owners.ts); the values never leave the caller.
 */
export function literalProviderValues(agentDirs: string[], options: { providerId?: string } = {}): { values: LiteralProviderValue[]; unreadable: Array<{ dir: string; file: "models.json" | "auth.json" }> } {
  const values: LiteralProviderValue[] = [];
  const unreadable: Array<{ dir: string; file: "models.json" | "auth.json" }> = [];
  for (const dir of [...new Set(agentDirs.map((entry) => resolve(entry)))]) {
    const read = (file: "models.json" | "auth.json") => {
      const path = join(dir, file);
      if (!existsSync(path)) return undefined;
      const parsed = readJsonObject(path, file);
      if (!parsed) unreadable.push({ dir, file });
      return parsed;
    };
    const models = read("models.json");
    const auth = read("auth.json");
    const sources: Array<[LiteralProviderValue["file"], FieldValue[]]> = [];
    if (models) sources.push(["models.json", modelsJsonFields(models, () => undefined)]);
    if (auth) sources.push(["auth.json", authJsonFields(auth)]);
    for (const [file, fields] of sources) {
      for (const { providerId, field, value, modelId } of fields) {
        if (options.providerId !== undefined && providerId !== options.providerId) continue;
        if (typeof value !== "string" || isBangKeySource(value) || configValueEnvNames(value).length > 0) continue;
        const text = literalConfigValueText(value).trim();
        if (text) values.push({ dir, file, providerId, field, ...(modelId === undefined ? {} : { modelId }), text });
      }
    }
    for (const [providerId, raw] of Object.entries(auth ?? {})) {
      if (options.providerId !== undefined && providerId !== options.providerId) continue;
      const credential = asRecord(raw);
      if (credential?.type !== "api_key") continue;
      for (const [name, value] of Object.entries(asRecord(credential.env) ?? {})) {
        if (typeof value === "string" && value.trim()) values.push({ dir, file: "auth.json", providerId, field: `stored env "${name}"`, text: value.trim() });
        // A Vertex service account key is kept as the gateway's own copy, named by this variable: its content is the
        // value Google is sent, so it is listed too (at most 256 KiB).
        if (name === "GOOGLE_APPLICATION_CREDENTIALS" && typeof value === "string" && resolve(value) === resolve(vertexServiceAccountPath(dir)) && existsSync(value)) {
          try {
            const content = statSync(value).size <= 256 * 1024 ? readFileSync(value, "utf-8").trim() : "";
            if (content) values.push({ dir, file: "auth.json", providerId, field: "stored service account key", text: content });
          } catch {
            unreadable.push({ dir, file: "auth.json" });
          }
        }
      }
    }
  }
  return { values, unreadable };
}

/** The field as Pi's resolver describes it, so a refusal reads the same wherever it is reported. */
export function refusedKeySourceDescription(source: Pick<RefusedKeySource, "providerId" | "field" | "modelId">): string {
  if (source.field === "API key") return `API key for provider "${source.providerId}"`;
  if (source.field === "stored API key") return `stored API key for provider "${source.providerId}"`;
  if (source.modelId !== undefined) return `model "${source.providerId}/${source.modelId}" ${source.field.slice(`model "${source.modelId}" `.length)}`;
  return `provider "${source.providerId}" ${source.field}`;
}

/** The error for a refused value: names the field, never the value. */
export function refusedKeySourceMessage(description: string, _source?: unknown): string {
  return `${printableKeySourceText(description)} isn't allowed as a key source; the host operator can allow it with ${PROVIDER_KEY_SOURCES_ENV}=1`;
}

/**
 * Why a key or header value of a provider whose key sources are pinned (providerKeyEnvNames: a local
 * provider, Ollama Cloud) isn't used, or undefined when it is: it runs a command, or it reads a variable other
 * than the provider's own. A literal (a stored secret) is always used. Any other provider: undefined.
 * Whatever MINDSTONE_ALLOW_PROVIDER_KEY_SOURCES says.
 */
export function pinnedKeySourceRefusal(providerId: string, value: string): { kind: "bang" } | { kind: "env"; name: string } | undefined {
  const allowed = providerKeyEnvNames(providerId);
  if (!allowed) return undefined;
  if (isBangKeySource(value)) return { kind: "bang" };
  const name = configValueEnvNames(value).find((entry) => !allowed.includes(entry));
  return name === undefined ? undefined : { kind: "env", name };
}

/** Whether the resolver's source (a command, or a variable by name) is refused for this provider by its pinned key sources. */
export function isPinnedKeySourceRefused(providerId: string, source: { kind: "bang" } | { kind: "env"; name: string }): boolean {
  const allowed = providerKeyEnvNames(providerId);
  if (!allowed) return false;
  return source.kind === "bang" || !allowed.includes(source.name);
}

/** The error for a pinned provider's refused value: the field, where it reads from, the rule and the fix. Never the value. */
export function pinnedKeySourceMessage(description: string, providerId: string, source: { kind: "bang" } | { kind: "env"; name: string }): string {
  const from = source.kind === "bang" ? "runs a command" : `reads ${printableKeySourceText(source.name)}`;
  return `${printableKeySourceText(description)} ${from}, so it isn't used: ${printableKeySourceText(providerKeyRule(providerId))}; ${printableKeySourceText(providerKeyFix(providerId))}`;
}

/** A pinned provider's key or header value that isn't used (pinnedKeySourceRefusal). Never carries the value. */
export type PinnedKeySourceRefusal = Pick<RefusedKeySource, "dir" | "file" | "providerId" | "field" | "modelId"> & {
  source: { kind: "bang" } | { kind: "env"; name: string };
};

/**
 * The pinned providers' (local providers', Ollama Cloud's) key and header values in these Pi agent
 * directories (models.json and auth.json) that aren't used: each runs a command or reads a variable other than
 * the provider's own. With `providerId`, only that provider's.
 */
export function findPinnedKeySourceRefusals(agentDirs: string[], options: { providerId?: string } = {}): PinnedKeySourceRefusal[] {
  const found: PinnedKeySourceRefusal[] = [];
  for (const dir of [...new Set(agentDirs.map((entry) => resolve(entry)))]) {
    const auth = readJsonObject(join(dir, "auth.json"), "auth.json");
    const models = readJsonObject(join(dir, "models.json"), "models.json");
    const sources: Array<[RefusedKeySource["file"], FieldValue[]]> = [];
    if (models) sources.push(["models.json", modelsJsonFields(models, () => undefined)]);
    if (auth) sources.push(["auth.json", authJsonFields(auth)]);
    for (const [file, fields] of sources) {
      for (const { providerId, field, value, modelId } of fields) {
        if (options.providerId !== undefined && providerId !== options.providerId) continue;
        if (typeof value !== "string") continue;
        const source = pinnedKeySourceRefusal(providerId, value);
        if (source) found.push({ dir, file, providerId, field, ...(modelId === undefined ? {} : { modelId }), source });
      }
    }
  }
  return found;
}

import { randomUUID } from "node:crypto";
import { chmodSync, existsSync, lstatSync, mkdirSync, readFileSync, renameSync, unlinkSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { runtimePathsFromEnv } from "../paths/runtime.js";
import { isModelsFileBusy, MODELS_JSON_BUSY, MODELS_JSON_LINK, withModelsFileLock } from "./models-file-lock.js";

/**
 * Isolated Pi models.json management for local (Ollama / LM Studio / OpenAI-compatible)
 * and Ollama Cloud providers.
 *
 * Pi's ModelRegistry merges custom providers from `<agentDir>/models.json` with its
 * built-in catalog, so registering a local endpoint here makes it a first-class
 * provider for both `pi` and `pi-session` routing without any MindStone-side client.
 * A provider is only "available" to Pi when it has an apiKey value (models.json) or
 * auth.json entry — local servers ignore the key, so presets carry a placeholder.
 */

export type IsolatedModelDefinition = {
  id: string;
  name?: string;
  contextWindow?: number;
  maxTokens?: number;
  reasoning?: boolean;
  input?: Array<"text" | "image">;
};

export type IsolatedProviderConfig = {
  name?: string;
  baseUrl?: string;
  api?: string;
  /** Literal key, or Pi config-value template like "$OLLAMA_API_KEY". Never log this. */
  apiKey?: string;
  headers?: Record<string, string>;
  authHeader?: boolean;
  models?: IsolatedModelDefinition[];
  modelOverrides?: Record<string, unknown>;
};

export type IsolatedModelsConfig = {
  providers: Record<string, IsolatedProviderConfig>;
};

export type LocalProviderPresetId = "ollama" | "lmstudio" | "openai-compatible" | "ollama-cloud";

export type LocalProviderPreset = {
  presetId: LocalProviderPresetId;
  providerId: string;
  name: string;
  baseUrl: string;
  api: string;
  /** Placeholder key for keyless local servers; makes the provider "available" to Pi. */
  placeholderApiKey?: string;
};

/** Ollama's OpenAI-compatible address when OLLAMA_BASE_URL isn't set. */
export const DEFAULT_OLLAMA_BASE_URL = "http://localhost:11434/v1";

/**
 * The Ollama address for chat models and memory embeddings: OLLAMA_BASE_URL
 * with any trailing slash trimmed, or DEFAULT_OLLAMA_BASE_URL. In a container,
 * OLLAMA_BASE_URL points both at Ollama on the host (#171), for example
 * http://host.docker.internal:11434/v1. The server's root, the form other
 * tools use (http://localhost:11434), gets Ollama's OpenAI-compatible /v1, so
 * chat doesn't 404 on /chat/completions; any other path is kept as given.
 */
export function ollamaBaseUrl(env: NodeJS.ProcessEnv = process.env): string {
  const value = env.OLLAMA_BASE_URL?.trim().replace(/\/+$/g, "");
  if (!value) return DEFAULT_OLLAMA_BASE_URL;
  try {
    const url = new URL(value);
    if ((url.protocol === "http:" || url.protocol === "https:") && url.pathname === "/" && !url.search && !url.hash) return `${value}/v1`;
  } catch {
    // Not a URL: used as given, and the provider check reports it.
  }
  return value;
}

export const LOCAL_PROVIDER_PRESETS: Record<LocalProviderPresetId, LocalProviderPreset> = {
  ollama: {
    presetId: "ollama",
    providerId: "ollama",
    name: "Ollama (local)",
    // Read on each use, so the preset follows the gateway's environment.
    get baseUrl() {
      return ollamaBaseUrl();
    },
    api: "openai-completions",
    placeholderApiKey: "ollama",
  },
  lmstudio: {
    presetId: "lmstudio",
    providerId: "lmstudio",
    name: "LM Studio (local)",
    baseUrl: "http://localhost:1234/v1",
    api: "openai-completions",
    placeholderApiKey: "lm-studio",
  },
  "openai-compatible": {
    presetId: "openai-compatible",
    providerId: "local-openai",
    name: "Local OpenAI-compatible server",
    baseUrl: "http://localhost:8080/v1",
    api: "openai-completions",
    placeholderApiKey: "local",
  },
  "ollama-cloud": {
    presetId: "ollama-cloud",
    providerId: "ollama-cloud",
    name: "Ollama Cloud",
    baseUrl: "https://ollama.com/v1",
    api: "openai-completions",
  },
};

/**
 * Whether a provider is a local one: the provider the Ollama, LM Studio or
 * OpenAI-compatible preset registers (ollama, lmstudio, local-openai), at an
 * address chosen when it is registered. A local provider's key comes only from
 * a key entered with mindstone config, a stored secret it owns, or the variable
 * localProviderKeyEnvName(id) names (PROVIDER_KEY_TEXTS). Ollama Cloud is not
 * local: its address is fixed.
 */
export function isLocalProviderId(providerId: string): boolean {
  return Object.values(LOCAL_PROVIDER_PRESETS).some((preset) => preset.placeholderApiKey !== undefined && preset.providerId === providerId);
}

/**
 * The one environment variable a local provider's key may be read from:
 * MINDSTONE_LOCAL_<ID>_API_KEY, where <ID> is the provider's id with every
 * character other than a letter or a digit as "_", upper-cased. ollama:
 * MINDSTONE_LOCAL_OLLAMA_API_KEY; lmstudio: MINDSTONE_LOCAL_LMSTUDIO_API_KEY;
 * local-openai: MINDSTONE_LOCAL_LOCAL_OPENAI_API_KEY.
 */
export function localProviderKeyEnvName(providerId: string): string {
  return `MINDSTONE_LOCAL_${providerId.replace(/[^A-Za-z0-9]/g, "_").toUpperCase()}_API_KEY`;
}

/**
 * The variables Ollama Cloud's key may be read from: OLLAMA_API_KEY, or MINDSTONE_OLLAMA_CLOUD_API_KEY. A host
 * key meant for one provider is never sent to another.
 */
export const OLLAMA_CLOUD_KEY_ENV_NAMES: readonly string[] = Object.freeze(["OLLAMA_API_KEY", "MINDSTONE_OLLAMA_CLOUD_API_KEY"]);

/**
 * The only environment variables a provider's key or header value may read, for the providers whose key
 * sources are pinned, or undefined for any other provider. A local provider (isLocalProviderId): its own
 * localProviderKeyEnvName. Ollama Cloud: OLLAMA_CLOUD_KEY_ENV_NAMES. A pinned provider's key otherwise comes
 * only from a literal: a key entered in setup, or a stored secret the provider owns (secret-owners.ts).
 */
export function providerKeyEnvNames(providerId: string): readonly string[] | undefined {
  if (isLocalProviderId(providerId)) return [localProviderKeyEnvName(providerId)];
  if (providerId === LOCAL_PROVIDER_PRESETS["ollama-cloud"].providerId) return OLLAMA_CLOUD_KEY_ENV_NAMES;
  return undefined;
}

function keyEnvNamesText(providerId: string): string {
  return (providerKeyEnvNames(providerId) ?? []).join(" or ");
}

/**
 * The rule and the fix for a pinned provider's key, one template each per kind. The doctor, every refusal (the
 * registration, the request path, the provider Test, chat turns) and docs/operations/LOCAL_MODELS.md use these
 * exact words: scripts/check-local-provider-key-fix-docs.mjs fails when the doc or the CHANGELOG quotes them
 * differently, and scripts/fixtures/provider-key-texts.json is the copy the Console's admin proxy checks against.
 * Placeholders: <id> the provider id, <preset> the preset that registers it, <VARIABLE> its own variable.
 * Checked facts: the Console's setup has a key field only for Ollama Cloud (a local preset has a placeholder key,
 * so the gateway lists it with needsKey false); mindstone config's local lane stores the key it is given as a
 * literal; the gateway reads its environment (.runtime/env.local, or gateway.env in the Docker stack) only when
 * it starts; and models.json keeps a variable's name until the provider is registered again.
 */
export const PROVIDER_KEY_TEXTS = Object.freeze({
  localRule: "a local provider's key comes only from a key entered with mindstone config, a stored secret it owns (<id>.key), or the variable <VARIABLE>",
  localFix: "register it again: run mindstone config --section routing on the gateway host and enter the key, or call POST /admin/providers/<preset> with \"secret\" naming <id>.key (stored first with POST /admin/secrets/<id>.key) or with \"env\" naming <VARIABLE> (set in the gateway's environment, then restart the gateway, which reads it only at start). Renaming the variable alone isn't enough: models.json keeps the old name until the provider is registered again. The Console has no key field for a local provider",
  cloudRule: "Ollama Cloud's key comes only from a key entered in the Console or with mindstone config, a stored secret it owns (<id>.key), or the variables <VARIABLE>",
  cloudFix: "register it again: in the Console's model setup choose Ollama Cloud and paste the key, or run mindstone config --section routing on the gateway host, or call POST /admin/providers/<preset> with \"env\" naming <VARIABLE> (set in the gateway's environment, then restart the gateway, which reads it only at start). Renaming the variable alone isn't enough: models.json keeps the old name until the provider is registered again",
});

/** A PROVIDER_KEY_TEXTS template with this provider's id, preset and variable(s) filled in. */
export function fillProviderKeyText(template: string, providerId: string): string {
  const preset = Object.values(LOCAL_PROVIDER_PRESETS).find((entry) => entry.providerId === providerId)?.presetId ?? providerId;
  return template.replace(/<id>/g, providerId).replace(/<preset>/g, preset).replace(/<VARIABLE>/g, keyEnvNamesText(providerId));
}

/** Where a pinned provider's key may come from (providerKeyEnvNames), for a message. */
export function providerKeyRule(providerId: string): string {
  return fillProviderKeyText(isLocalProviderId(providerId) ? PROVIDER_KEY_TEXTS.localRule : PROVIDER_KEY_TEXTS.cloudRule, providerId);
}

/** The fix for a pinned provider's key that comes from anywhere else: where to register it again. */
export function providerKeyFix(providerId: string): string {
  return fillProviderKeyText(isLocalProviderId(providerId) ? PROVIDER_KEY_TEXTS.localFix : PROVIDER_KEY_TEXTS.cloudFix, providerId);
}

/**
 * A literal value for a Pi config field such as `apiKey`. Pi treats these
 * fields as templates: a leading "!" runs a shell command and "$VAR" or
 * "${VAR}" reads an environment variable. A key that should be used as it
 * is (a stored secret) is escaped: "$$" is a literal "$" and a leading "$!"
 * a literal "!" (resolve-config-value.ts).
 */
export function literalConfigValue(value: string): string {
  const escaped = value.replace(/\$/g, "$$$$");
  return escaped.startsWith("!") ? `$!${escaped.slice(1)}` : escaped;
}

/** The value literalConfigValue escaped, as it was stored. */
export function literalConfigValueText(stored: string): string {
  const unbanged = stored.startsWith("$!") ? `!${stored.slice(2)}` : stored;
  return unbanged.replace(/\$\$/g, "$");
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

/** A model id a provider listing may register: short, printable, no spaces or control/bidi characters. */
export const MODEL_ID_PATTERN = /^[^\s\u0000-\u001f\u007f-\u009f\u200b-\u200f\u202a-\u202e\u2066-\u2069]{1,200}$/;

export function isolatedModelsPath(agentDir: string): string {
  return join(agentDir, "models.json");
}

export type IsolatedModelsReadResult = {
  path: string;
  exists: boolean;
  config: IsolatedModelsConfig;
  error?: string;
};

export function readIsolatedModelsConfig(agentDir: string): IsolatedModelsReadResult {
  const path = isolatedModelsPath(agentDir);
  if (!existsSync(path)) {
    return { path, exists: false, config: { providers: {} } };
  }
  try {
    const parsed = JSON.parse(readFileSync(path, "utf-8")) as unknown;
    const providers = parsed && typeof parsed === "object" && !Array.isArray(parsed)
      ? (parsed as { providers?: unknown }).providers
      : undefined;
    if (!providers || typeof providers !== "object" || Array.isArray(providers)) {
      return { path, exists: true, config: { providers: {} }, error: "models.json has no valid providers object" };
    }
    return { path, exists: true, config: { providers: providers as Record<string, IsolatedProviderConfig> } };
  } catch (error) {
    return {
      path,
      exists: true,
      config: { providers: {} },
      error: `models.json is not valid JSON: ${error instanceof Error ? error.message : String(error)}`,
    };
  }
}

function mergeModelLists(
  existing: IsolatedModelDefinition[] | undefined,
  incoming: IsolatedModelDefinition[] | undefined,
): IsolatedModelDefinition[] | undefined {
  if (!incoming?.length) return existing;
  const merged = [...(existing ?? [])];
  for (const model of incoming) {
    const index = merged.findIndex((entry) => entry.id === model.id);
    if (index === -1) merged.push(model);
    else merged[index] = { ...merged[index], ...model };
  }
  return merged;
}

export type UpsertIsolatedProviderResult = {
  path: string;
  wrote: boolean;
  providerId: string;
  modelCount: number;
  error?: string;
};

/**
 * Runs a models.json writer's read, merge and write under the models.json lock
 * (withModelsFileLock). When another process holds the lock past the wait, the
 * writer answers `busy` instead (MODELS_JSON_BUSY) and writes nothing.
 */
function underModelsFileLock<T>(agentDir: string, busy: (path: string) => T, body: () => T): T {
  try {
    return withModelsFileLock(agentDir, body);
  } catch (error) {
    if (isModelsFileBusy(error)) return busy(isolatedModelsPath(agentDir));
    throw error;
  }
}

/**
 * Why models.json at `path` can't be written over, when it is a link (a dangling
 * one included): the write renames a new file over the path, which would replace
 * the link unasked (#500, Q9). Undefined for a file, or for no file yet.
 */
function modelsJsonLinkRefusal(path: string): string | undefined {
  try {
    return lstatSync(path).isSymbolicLink() ? MODELS_JSON_LINK : undefined;
  } catch (error) {
    return (error as NodeJS.ErrnoException).code === "ENOENT" ? undefined : "models.json can't be read";
  }
}

/**
 * Merge a provider definition into the isolated models.json. Existing providers and
 * models are preserved; incoming fields win on conflict. Refuses to write over a
 * models.json that exists but cannot be parsed, so a hand-edited file is never lost,
 * or one that is a link. The read, merge and write hold the models.json lock, so a
 * write by another process in the meantime is never lost; a dry run reads only.
 */
export function upsertIsolatedProvider(
  agentDir: string,
  providerId: string,
  provider: IsolatedProviderConfig,
  options: { dryRun?: boolean; replace?: boolean; removeModelIds?: string[] } = {},
): UpsertIsolatedProviderResult {
  if (options.dryRun) return upsertIsolatedProviderNow(agentDir, providerId, provider, options);
  return underModelsFileLock(
    agentDir,
    (path) => ({ path, wrote: false, providerId, modelCount: 0, error: MODELS_JSON_BUSY }),
    () => upsertIsolatedProviderNow(agentDir, providerId, provider, options),
  );
}

function upsertIsolatedProviderNow(
  agentDir: string,
  providerId: string,
  provider: IsolatedProviderConfig,
  options: { dryRun?: boolean; replace?: boolean; removeModelIds?: string[] },
): UpsertIsolatedProviderResult {
  const linkRefusal = modelsJsonLinkRefusal(isolatedModelsPath(agentDir));
  if (linkRefusal) return { path: isolatedModelsPath(agentDir), wrote: false, providerId, modelCount: 0, error: linkRefusal };
  const current = readIsolatedModelsConfig(agentDir);
  if (current.error) {
    return { path: current.path, wrote: false, providerId, modelCount: 0, error: current.error };
  }
  const existing = current.config.providers[providerId];
  // replace: the definition is written as given, so nothing from an earlier
  // registration (models, headers) carries over to a new address.
  const merged: IsolatedProviderConfig = options.replace
    ? provider
    : {
        ...existing,
        ...provider,
        // removeModelIds: ids a fresh listing leaves out on purpose (a local Ollama's
        // embedding models), taken out of what an earlier registration stored too.
        models: mergeModelLists(existing?.models, provider.models)?.filter((model) => !options.removeModelIds?.includes(model.id)),
      };
  const nextConfig: IsolatedModelsConfig = {
    providers: { ...current.config.providers, [providerId]: merged },
  };
  const modelCount = merged.models?.length ?? 0;
  if (options.dryRun) {
    return { path: current.path, wrote: false, providerId, modelCount };
  }
  writeIsolatedModelsConfig(agentDir, current.path, nextConfig);
  return { path: current.path, wrote: true, providerId, modelCount };
}

/**
 * Removes a provider from the isolated models.json; refuses to rewrite a file that can't be parsed, or one that is a
 * link. The read and write hold the models.json lock.
 */
export function removeIsolatedProvider(agentDir: string, providerId: string): { path: string; removed: boolean; error?: string } {
  return underModelsFileLock(
    agentDir,
    (path) => ({ path, removed: false, error: MODELS_JSON_BUSY }),
    () => removeIsolatedProviderNow(agentDir, providerId),
  );
}

function removeIsolatedProviderNow(agentDir: string, providerId: string): { path: string; removed: boolean; error?: string } {
  const linkRefusal = modelsJsonLinkRefusal(isolatedModelsPath(agentDir));
  if (linkRefusal) return { path: isolatedModelsPath(agentDir), removed: false, error: linkRefusal };
  const current = readIsolatedModelsConfig(agentDir);
  if (current.error) return { path: current.path, removed: false, error: current.error };
  if (!Object.hasOwn(current.config.providers, providerId)) return { path: current.path, removed: false };
  const providers = { ...current.config.providers };
  delete providers[providerId];
  writeIsolatedModelsConfig(agentDir, current.path, { providers });
  return { path: current.path, removed: true };
}

/**
 * Records what each model takes (`input`) for models that have no `input` yet
 * (#296, #498). models.json is read now, so whatever changed in it since the
 * caller looked (a provider added, a model removed, a value set on the host)
 * is kept: only the `input` of a model still listed without one is set. A
 * model with an `input` keeps it. Writes nothing when nothing changes, and
 * refuses to rewrite a file that can't be parsed, or one that is a link (the
 * write renames a new file over it, which would replace the link unasked).
 * The read and write hold the models.json lock.
 */
export function recordIsolatedModelInputs(
  agentDir: string,
  providerId: string,
  inputs: ReadonlyMap<string, Array<"text" | "image">>,
): { path: string; recorded: string[]; error?: string } {
  return underModelsFileLock(
    agentDir,
    (path) => ({ path, recorded: [], error: MODELS_JSON_BUSY }),
    () => recordIsolatedModelInputsNow(agentDir, providerId, inputs),
  );
}

function recordIsolatedModelInputsNow(
  agentDir: string,
  providerId: string,
  inputs: ReadonlyMap<string, Array<"text" | "image">>,
): { path: string; recorded: string[]; error?: string } {
  const current = readIsolatedModelsConfig(agentDir);
  if (current.error) return { path: current.path, recorded: [], error: current.error };
  try {
    if (lstatSync(current.path).isSymbolicLink()) return { path: current.path, recorded: [], error: MODELS_JSON_LINK };
  } catch {
    return { path: current.path, recorded: [], error: "models.json can't be read" };
  }
  const provider = Object.hasOwn(current.config.providers, providerId) ? current.config.providers[providerId] : undefined;
  if (!provider || !Array.isArray(provider.models)) return { path: current.path, recorded: [] };
  const recorded: string[] = [];
  const models = provider.models.map((model) => {
    const input = model && typeof model === "object" && model.input === undefined ? inputs.get(model.id) : undefined;
    if (!input) return model;
    recorded.push(model.id);
    return { ...model, input: [...input] };
  });
  if (recorded.length === 0) return { path: current.path, recorded };
  writeIsolatedModelsConfig(agentDir, current.path, { providers: { ...current.config.providers, [providerId]: { ...provider, models } } });
  return { path: current.path, recorded };
}

/**
 * Puts back a models.json that `mindstone reset --keep-pi-auth` kept, byte for byte, under the models.json lock and
 * with the same 0600 write as every other writer. Refuses a path that is a link.
 */
export function restoreIsolatedModelsFile(agentDir: string, content: Buffer): { path: string; restored: boolean; error?: string } {
  return underModelsFileLock(
    agentDir,
    (path) => ({ path, restored: false, error: MODELS_JSON_BUSY }),
    () => restoreIsolatedModelsFileNow(agentDir, content),
  );
}

function restoreIsolatedModelsFileNow(agentDir: string, content: Buffer): { path: string; restored: boolean; error?: string } {
  const path = isolatedModelsPath(agentDir);
  const linkRefusal = modelsJsonLinkRefusal(path);
  if (linkRefusal) return { path, restored: false, error: linkRefusal };
  writeIsolatedModelsBytes(agentDir, path, content);
  return { path, restored: true };
}

function writeIsolatedModelsConfig(agentDir: string, path: string, nextConfig: IsolatedModelsConfig): void {
  writeIsolatedModelsBytes(agentDir, path, `${JSON.stringify(nextConfig, null, 2)}\n`);
}

function writeIsolatedModelsBytes(agentDir: string, path: string, content: string | Buffer): void {
  mkdirSync(agentDir, { recursive: true, mode: 0o700 });
  // Written to a new 0600 file and renamed over the old one, so a crash can't
  // leave a truncated models.json and the key is never in a wider-mode file.
  const temp = `${path}.tmp-${randomUUID().slice(0, 8)}`;
  try {
    writeFileSync(temp, content, { mode: 0o600 });
    chmodSync(temp, 0o600);
    renameSync(temp, path);
  } catch (error) {
    try {
      unlinkSync(temp);
    } catch {
      // Never written.
    }
    throw error;
  }
}

export type ProbeModelsResult =
  | { ok: true; baseUrl: string; models: Array<{ id: string }> }
  | { ok: false; baseUrl: string; error: string };

function normalizeBaseUrl(baseUrl: string): string {
  return baseUrl.replace(/\/+$/, "");
}

/** How many models are asked about; the rest are kept unasked. */
const OLLAMA_SHOW_MAX = 100;
const OLLAMA_SHOW_BATCH = 8;
const OLLAMA_SHOW_MAX_BYTES = 2 * 1024 * 1024;

/**
 * Of an Ollama server's model ids, the ones that can chat. Ollama's
 * OpenAI-compatible list (`/v1/models`) names every pulled model, embedding
 * models included, so the chat-model picker offered `nomic-embed-text`.
 * Ollama's own API says what each model does: `POST /api/show` answers
 * `capabilities`, such as ["completion", "tools"] or ["embedding"]. A model
 * is dropped only when the server says so itself: it lists capabilities and
 * "completion" is not among them. Anything else keeps the model: no answer,
 * an error, an older Ollama with no `capabilities`, or a base URL that isn't
 * Ollama's `/v1`. If every model would be dropped, all are kept, so a
 * registration never ends with no models because of this check.
 * `vision` lists the kept ids whose capabilities include "vision" (#228): they
 * are registered as reading images, so a turn's images go to them. `noVision`
 * lists the kept ids Ollama answered for without "vision": registered as text
 * only, so a model that no longer reads images stops being sent them. A model
 * with no answer is in neither, and keeps what was stored: a lookup that fails
 * (an error status, no answer in time, a body that isn't JSON, a redirect) says
 * nothing about the model.
 * Every lookup is sent with no key: Ollama Cloud answers `/api/show` without
 * one, as a local Ollama does (#498). `retryKey` is the one exception: a model
 * whose keyless lookup answers 401 or 403 is asked once more with that key, at
 * the same address, still refusing redirects, with its own per-request limit.
 * Once a keyed retry is itself refused (401 or 403) before any keyed retry
 * succeeded, no other model is retried with the key; after a success, a 401 or
 * 403 refuses only that model. Only Ollama Cloud's registration and start-up
 * check pass it, for its fixed address. It is called at most once, only when such an answer
 * comes, and inside the shared limit; `keyed` lists the models that answered
 * only then. `notChat` lists the models that answered without "completion"
 * (embedding models), whether or not they are dropped.
 */
export async function ollamaChatModelIds(params: {
  /** The OpenAI-compatible base URL, ending in /v1. */
  baseUrl: string;
  ids: string[];
  /** For all the lookups together: registration answers inside the Console proxy's 15 seconds. */
  timeoutMs?: number;
  /** For each lookup on its own; without it, only the shared limit applies. */
  requestTimeoutMs?: number;
  /** The key for the single retry after a 401 or 403; undefined: no retry. Never logged or returned. */
  retryKey?: () => Promise<string | undefined>;
  fetchImpl?: typeof fetch;
}): Promise<{ ids: string[]; dropped: string[]; vision: string[]; noVision: string[]; keyed: string[]; notChat: string[] }> {
  const base = normalizeBaseUrl(params.baseUrl);
  if (!/\/v1$/.test(base)) return { ids: params.ids, dropped: [], vision: [], noVision: [], keyed: [], notChat: [] };
  const root = base.slice(0, -"/v1".length);
  const fetchImpl = params.fetchImpl ?? fetch;
  // One deadline for every lookup: a server that stops answering costs this long, once.
  const controller = new AbortController();
  const timeout = setTimeout(() => controller.abort(), params.timeoutMs ?? 6_000);
  const vision = new Set<string>();
  const noVision = new Set<string>();
  const keyed = new Set<string>();
  const notChat = new Set<string>();
  const ask = (id: string, key?: string): Promise<Response> =>
    fetchImpl(`${root}/api/show`, {
      method: "POST",
      headers: { "content-type": "application/json", ...(key ? { authorization: `Bearer ${key}` } : {}) },
      body: JSON.stringify({ model: id }),
      redirect: "error",
      signal: params.requestTimeoutMs ? AbortSignal.any([controller.signal, AbortSignal.timeout(params.requestTimeoutMs)]) : controller.signal,
    });
  let retryKey: Promise<string | undefined> | undefined;
  const keyOnce = (): Promise<string | undefined> => (retryKey ??= params.retryKey ? params.retryKey().catch(() => undefined) : Promise.resolve(undefined));
  // Resolving the key counts against the shared limit: when it ends, the retry is given up.
  const stopped = new Promise<undefined>((resolve) => controller.signal.addEventListener("abort", () => resolve(undefined), { once: true }));
  // The key's verdict. Until a keyed retry succeeds or the key is refused, keyed retries go one at a time, so a key
  // the service refuses is sent once, not once for each model waiting in a batch: refused (401 or 403
  // before any keyed success), it isn't sent again; accepted (a keyed retry answered with success), the rest go
  // without waiting for each other. A 401 or 403 after the key was accepted refuses only that model.
  let keyRefused = false;
  let keyAccepted = false;
  let deciding = false;
  const waiting: Array<() => void> = [];
  const wake = (all: boolean) => {
    for (const resolve of all ? waiting.splice(0) : waiting.splice(0, 1)) resolve();
  };
  void stopped.then(() => wake(true));
  const sendKeyed = async (id: string): Promise<Response | undefined> => {
    const key = await Promise.race([keyOnce(), stopped]);
    if (!key || keyRefused || controller.signal.aborted) return undefined;
    const keyedResponse = await ask(id, key);
    if (keyedResponse.status === 401 || keyedResponse.status === 403) {
      if (!keyAccepted) keyRefused = true;
    } else if (keyedResponse.ok) keyAccepted = true;
    return keyedResponse;
  };
  const askWithKey = async (id: string): Promise<Response | undefined> => {
    for (;;) {
      if (keyRefused || controller.signal.aborted) return undefined;
      if (keyAccepted) return sendKeyed(id);
      if (!deciding) {
        deciding = true;
        try {
          return await sendKeyed(id);
        } finally {
          deciding = false;
          // A verdict releases everyone waiting; no verdict (an error, a redirect, no answer) lets the next one try.
          wake(keyAccepted || keyRefused);
        }
      }
      await Promise.race([new Promise<void>((resolve) => waiting.push(resolve)), stopped]);
    }
  };
  const cannotChat = async (id: string): Promise<boolean> => {
    if (controller.signal.aborted) return false;
    try {
      let response = await ask(id);
      let withKey = false;
      // Only a refusal for want of a key is asked again, once; any other failure is final.
      if ((response.status === 401 || response.status === 403) && params.retryKey && !keyRefused) {
        await response.body?.cancel().catch(() => undefined);
        const keyedResponse = await askWithKey(id);
        if (!keyedResponse) return false;
        response = keyedResponse;
        withKey = true;
      }
      if (!response.ok) return false;
      // A model's description is small. Reading stops at the cap, so a server that
      // never stops sending can't fill the gateway's memory.
      const reader = response.body?.getReader();
      if (!reader) return false;
      const chunks: Uint8Array[] = [];
      let size = 0;
      for (;;) {
        const { done, value } = await reader.read();
        if (done) break;
        size += value.byteLength;
        if (size > OLLAMA_SHOW_MAX_BYTES) {
          await reader.cancel().catch(() => undefined);
          return false;
        }
        chunks.push(value);
      }
      const text = Buffer.concat(chunks).toString("utf-8");
      const body = JSON.parse(text) as { capabilities?: unknown };
      const capabilities = Array.isArray(body?.capabilities) ? body.capabilities.filter((value): value is string => typeof value === "string") : [];
      if (capabilities.includes("completion")) {
        (capabilities.includes("vision") ? vision : noVision).add(id);
        if (withKey) keyed.add(id);
      } else if (capabilities.length > 0) notChat.add(id);
      return capabilities.length > 0 && !capabilities.includes("completion");
    } catch {
      return false;
    }
  };
  const asked = params.ids.slice(0, OLLAMA_SHOW_MAX);
  const dropped = new Set<string>();
  try {
    for (let start = 0; start < asked.length; start += OLLAMA_SHOW_BATCH) {
      const batch = asked.slice(start, start + OLLAMA_SHOW_BATCH);
      const verdicts = await Promise.all(batch.map(cannotChat));
      batch.forEach((id, index) => { if (verdicts[index]) dropped.add(id); });
    }
  } finally {
    clearTimeout(timeout);
  }
  const ids = params.ids.filter((id) => !dropped.has(id));
  if (ids.length === 0) return { ids: params.ids, dropped: [], vision: params.ids.filter((id) => vision.has(id)), noVision: params.ids.filter((id) => noVision.has(id)), keyed: params.ids.filter((id) => keyed.has(id)), notChat: params.ids.filter((id) => notChat.has(id)) };
  return { ids, dropped: [...dropped], vision: ids.filter((id) => vision.has(id)), noVision: ids.filter((id) => noVision.has(id)), keyed: ids.filter((id) => keyed.has(id)), notChat: params.ids.filter((id) => notChat.has(id)) };
}

/**
 * List models from an OpenAI-compatible endpoint (`GET <baseUrl>/models`). Works for
 * Ollama (local and Cloud), LM Studio, vLLM, and other OpenAI-compatible servers.
 */
/** The most of a model listing that is read; a bigger one is refused. */
const PROBE_MAX_BYTES = 1024 * 1024;

export async function probeOpenAiCompatibleModels(params: {
  baseUrl: string;
  apiKey?: string;
  /** Extra request headers (an enterprise gateway's), sent with the key. */
  headers?: Record<string, string>;
  /** false: a redirect is an error, so the key and headers only reach this address. */
  followRedirects?: boolean;
  timeoutMs?: number;
}): Promise<ProbeModelsResult> {
  const baseUrl = normalizeBaseUrl(params.baseUrl);
  const controller = new AbortController();
  const timeout = setTimeout(() => controller.abort(), params.timeoutMs ?? 5_000);
  try {
    const response = await fetch(`${baseUrl}/models`, {
      headers: params.apiKey || params.headers ? { ...params.headers, ...(params.apiKey ? { Authorization: `Bearer ${params.apiKey}` } : {}) } : undefined,
      redirect: params.followRedirects === false ? "error" : "follow",
      signal: controller.signal,
    });
    if (!response.ok) {
      return { ok: false, baseUrl, error: `HTTP ${response.status} from ${baseUrl}/models` };
    }
    // Read at most PROBE_MAX_BYTES: the server can be anywhere, and its answer
    // is kept in memory and written to models.json.
    const reader = response.body?.getReader();
    const chunks: Uint8Array[] = [];
    let size = 0;
    if (reader) {
      for (;;) {
        const { done, value } = await reader.read();
        if (done) break;
        size += value.byteLength;
        if (size > PROBE_MAX_BYTES) {
          await reader.cancel();
          return { ok: false, baseUrl, error: `The model list at ${baseUrl}/models is too large` };
        }
        chunks.push(value);
      }
    }
    let body: { data?: Array<{ id?: unknown }> };
    try {
      body = JSON.parse(Buffer.concat(chunks).toString("utf-8")) as { data?: Array<{ id?: unknown }> };
    } catch {
      return { ok: false, baseUrl, error: `${baseUrl}/models did not answer with a model list` };
    }
    const seen = new Set<string>();
    const models = (Array.isArray(body?.data) ? body.data : [])
      .map((entry) => (entry && typeof entry.id === "string" ? entry.id.trim() : ""))
      .filter((id) => MODEL_ID_PATTERN.test(id) && !seen.has(id) && Boolean(seen.add(id)))
      .slice(0, 500)
      .map((id) => ({ id }));
    if (models.length === 0) {
      return { ok: false, baseUrl, error: `Endpoint responded but listed no usable models (${baseUrl}/models)` };
    }
    return { ok: true, baseUrl, models };
  } catch (error) {
    const message = error instanceof Error && error.name === "AbortError"
      ? `Timed out after ${params.timeoutMs ?? 5_000}ms`
      : "Could not connect";
    return { ok: false, baseUrl, error: `${message} (${baseUrl}/models)` };
  } finally {
    clearTimeout(timeout);
  }
}

/** Where the key for a provider's registration listing comes from: a stored secret's value, or a variable's name. */
export type ProviderProbeKey = { secret: string } | { env: string };

/**
 * A provider's model listing at registration (probeOpenAiCompatibleModels).
 * For a provider whose key sources are pinned (providerKeyEnvNames: a local
 * provider, Ollama Cloud), a key from a variable is read and sent only when the
 * variable is one of its own: from any other variable nothing is read or sent,
 * and the address isn't asked at all (`refused`). A stored secret's value, and
 * every header value, is sent only when it isn't a copy of a stored secret the
 * provider doesn't own (the stored secret ownership rule, crossOwnerSecretCopy,
 * looked up in memory); otherwise nothing is sent (`refused`). Any other provider
 * is asked with the key as given.
 */
export async function probeProviderModels(params: {
  providerId: string;
  baseUrl: string;
  key?: ProviderProbeKey;
  /** Extra request headers (an enterprise gateway's), sent with the key. */
  headers?: Record<string, string>;
  /** false: a redirect is an error, so the key and headers only reach this address. */
  followRedirects?: boolean;
  env?: NodeJS.ProcessEnv;
  /** The data folder whose stored secrets the ownership rule reads (default: this process's runtime). */
  dataDir?: string;
  timeoutMs?: number;
}): Promise<ProbeModelsResult & { refused?: true }> {
  const key = providerProbeKeyValue(params.providerId, params.key, params.env);
  if ("refused" in key) {
    return { ok: false, baseUrl: normalizeBaseUrl(params.baseUrl), error: key.refused, refused: true };
  }
  // Loaded here, not at the top: secret-owners.ts reads this module's presets when it loads.
  const { crossOwnerSecretCopy, crossOwnerCopyMessage } = await import("../security/secret-owners.js");
  const dataDir = params.dataDir ?? runtimePathsFromEnv(params.env ?? process.env).dataDir;
  const user = { kind: "provider" as const, id: params.providerId };
  const sent: Array<[string, string]> = [
    ...(params.key && "secret" in params.key ? [[`API key for provider "${params.providerId}"`, params.key.secret] as [string, string]] : []),
    ...Object.entries(params.headers ?? {}).map(([name, value]) => [`provider "${params.providerId}" header "${name}"`, value] as [string, string]),
  ];
  for (const [description, value] of sent) {
    // At registration: a copy the provider owns goes only to the address it was entered for, or binds to this one.
    const copy = crossOwnerSecretCopy(dataDir, user, value, [], { address: params.baseUrl, allowUnbound: true });
    if (copy) return { ok: false, baseUrl: normalizeBaseUrl(params.baseUrl), error: crossOwnerCopyMessage(description, user, copy), refused: true };
  }
  return probeOpenAiCompatibleModels({
    baseUrl: params.baseUrl,
    apiKey: key.apiKey,
    ...(params.headers ? { headers: params.headers } : {}),
    ...(params.followRedirects !== undefined ? { followRedirects: params.followRedirects } : {}),
    ...(params.timeoutMs !== undefined ? { timeoutMs: params.timeoutMs } : {}),
  });
}

/**
 * The key a registration sends (the listing, and Ollama Cloud's keyed retry), read only from a source the
 * provider allows: a stored secret's value as it is; a variable only when providerKeyEnvNames allows it for a
 * provider whose key sources are pinned, else `refused` (with the rule) and nothing is read.
 */
export function providerProbeKeyValue(providerId: string, key: ProviderProbeKey | undefined, env: NodeJS.ProcessEnv = process.env): { apiKey?: string } | { refused: string } {
  if (!key) return {};
  if ("secret" in key) return { apiKey: key.secret };
  const allowed = providerKeyEnvNames(providerId);
  if (allowed && !allowed.includes(key.env)) return { refused: `the key can't come from that variable: ${providerKeyRule(providerId)}` };
  const value = env[key.env];
  return value === undefined ? {} : { apiKey: value };
}

export type IsolatedProviderStatus = {
  providerId: string;
  name?: string;
  baseUrl?: string;
  api?: string;
  modelCount: number;
  /** Sanitized auth summary — never contains key material. */
  auth: string;
};

export type IsolatedModelsStatus = {
  path: string;
  exists: boolean;
  providers: IsolatedProviderStatus[];
  error?: string;
};

function sanitizedAuthSummary(apiKey: string | undefined): string {
  if (!apiKey) return "none (uses isolated auth.json if present)";
  if (apiKey.startsWith("!")) return "command (refused as a key source unless the host allows it)";
  const envVars = configValueEnvNames(apiKey);
  if (envVars.length) return `env: ${envVars.join(", ")}`;
  return "models.json key (stored)";
}

/** Sanitized view of custom providers in the isolated models.json for the doctor. */
export function getIsolatedModelsStatus(agentDir: string): IsolatedModelsStatus {
  const read = readIsolatedModelsConfig(agentDir);
  return {
    path: read.path,
    exists: read.exists,
    error: read.error,
    providers: Object.entries(read.config.providers).map(([providerId, provider]) => ({
      providerId,
      name: provider.name,
      baseUrl: provider.baseUrl,
      api: provider.api,
      modelCount: provider.models?.length ?? 0,
      auth: sanitizedAuthSummary(provider.apiKey),
    })),
  };
}

import { chmodSync, existsSync, lstatSync, readFileSync, statSync } from "node:fs";
import { join, resolve } from "node:path";
import { pathToFileURL } from "node:url";
import { guardEnterpriseEndpoints } from "./enterprise-redirect-guard.js";
import { PiSessionModelCallFailedError, PiSessionModelNoTextError } from "./pi-session-executor.js";
import type { MindStoneChatRequest, MindStoneChatResult, MindStoneModelInfo, MindStoneModelProvider, MindStoneProviderInfo } from "@mindstone-agent/core";
import { loadPiImageProcessor, modelReadsImages, piImageNormalizer, prepareTurnImages, turnImagesRequestFromMetadata, visionModelDescriber } from "./turn-images.js";
import { neutralizeProviderPayload } from "@mindstone-agent/core";
import { CLASSIFICATION_MODEL_CHECK_METADATA_KEY, type ClassificationModelCheck } from "@mindstone-agent/core";
import { recordPiModelCall } from "./usage-ledger.js";
import { guardModelRuntime } from "./classification-runtime.js";
import { crossOwnerSecretRefusal, installProviderKeySourcePolicy, providerKeySourceRefusal, providerMissingKeyMessage, refusedKeySourceProviders, withoutKeyCommandText } from "./provider-key-sources.js";
import { sinkRefusalFor } from "./egress-guard.js";

type PiModel = {
  id: string;
  name: string;
  api: string;
  provider: string;
  contextWindow: number;
  maxTokens: number;
  input?: string[];
};

const EMPTY_USAGE = {
  input: 0,
  output: 0,
  cacheRead: 0,
  cacheWrite: 0,
  totalTokens: 0,
  cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 },
};

type PiAuthStatus = {
  configured: boolean;
  source?: "stored" | "runtime" | "environment" | "fallback" | "models_json_key" | "models_json_command";
  label?: string;
};

type PiRegistry = {
  getAll(): PiModel[];
  getAvailable(): PiModel[];
  find(provider: string, modelId: string): PiModel | undefined;
  hasConfiguredAuth?(model: PiModel): boolean;
  getProviderDisplayName(provider: string): string;
  getProviderAuthStatus(provider: string): PiAuthStatus;
  getApiKeyAndHeaders(model: PiModel): Promise<{ ok: true; apiKey?: string; headers?: Record<string, string | null>; baseUrl?: string; env?: Record<string, string> } | { ok: false; error: string }>;
};

/** Pi's model and auth runtime (Pi 0.87, #127): it resolves each provider's auth, base URL included. */
type PiModelRuntime = {
  completeSimple(model: PiModel, context: unknown, options?: Record<string, unknown>): Promise<unknown>;
};

/** Pi 0.87's credential store: locked, 0600 writes to one auth.json. */
type PiAuthStorage = {
  modify(provider: string, fn: (current: unknown) => Promise<unknown>): Promise<unknown>;
  delete(provider: string): Promise<void>;
};

type PiProviderModules = {
  ModelRuntime: { create(options: { authPath: string; modelsPath: string | null; allowModelNetwork?: boolean }): Promise<PiModelRuntime> };
  ModelRegistry: new (runtime: PiModelRuntime) => PiRegistry;
  AuthStorage: { create(path: string): PiAuthStorage };
  FileAuthStorageBackend: new (path: string) => {
    withLockAsync<T>(fn: (current: string | undefined) => Promise<{ result: T; next?: string }>, options?: { signal?: AbortSignal }): Promise<T>;
  };
};

export type PiMindStoneProviderOptions = {
  projectRoot?: string;
  agentDir?: string;
  defaultProvider?: string;
  defaultModel?: string;
};

function projectRootFromEnv(): string {
  return resolve(process.env.MINDSTONE_AGENT_ROOT ?? process.cwd());
}

async function importFromProject<T>(projectRoot: string, path: string): Promise<T> {
  return import(pathToFileURL(join(projectRoot, path)).href) as Promise<T>;
}

async function loadPiProviderModules(projectRoot: string): Promise<PiProviderModules> {
  // Provider key sources (GHSA-95v5-rhf2-g45c): the policy is in place before any Pi runtime exists.
  await installProviderKeySourcePolicy(projectRoot);
  const [{ ModelRuntime }, { ModelRegistry }, { AuthStorage, FileAuthStorageBackend }] = await Promise.all([
    importFromProject<{ ModelRuntime: PiProviderModules["ModelRuntime"] }>(projectRoot, "vendor/pi/packages/coding-agent/dist/core/model-runtime.js"),
    importFromProject<{ ModelRegistry: PiProviderModules["ModelRegistry"] }>(projectRoot, "vendor/pi/packages/coding-agent/dist/core/model-registry.js"),
    importFromProject<{ AuthStorage: PiProviderModules["AuthStorage"]; FileAuthStorageBackend: PiProviderModules["FileAuthStorageBackend"] }>(projectRoot, "vendor/pi/packages/coding-agent/dist/core/auth-storage.js"),
  ]);
  return { ModelRuntime, ModelRegistry, AuthStorage, FileAuthStorageBackend };
}

function toModelInfo(model: PiModel): MindStoneModelInfo {
  return {
    id: `${model.provider}/${model.id}`,
    provider: model.provider,
    name: model.name,
    contextWindowTokens: model.contextWindow,
    maxOutputTokens: model.maxTokens,
    ...modelInput(model.input),
  };
}

/** Pi's `input` list, kept to the values it can hold; anything else leaves it out (#297). */
function modelInput(input: unknown): { input?: Array<"text" | "image"> } {
  if (!Array.isArray(input)) return {};
  const known = input.filter((item): item is "text" | "image" => item === "text" || item === "image");
  return known.length > 0 ? { input: [...new Set(known)] } : {};
}

function textFromAssistantMessage(message: unknown): string {
  if (!message || typeof message !== "object") return "";
  const content = (message as { content?: unknown }).content;
  if (!Array.isArray(content)) return "";
  return content
    .map((part) => {
      if (!part || typeof part !== "object") return "";
      const record = part as Record<string, unknown>;
      if (record.type === "text" && typeof record.text === "string") return record.text;
      if (record.type === "thinking" && typeof record.thinking === "string") return "";
      return "";
    })
    .filter(Boolean)
    .join("\n");
}

function usageFromAssistantMessage(message: unknown): MindStoneChatResult["usage"] {
  if (!message || typeof message !== "object") return undefined;
  const usage = (message as { usage?: unknown }).usage;
  if (!usage || typeof usage !== "object") return undefined;
  const record = usage as Record<string, unknown>;
  return {
    inputTokens: typeof record.input === "number" ? record.input : undefined,
    outputTokens: typeof record.output === "number" ? record.output : undefined,
    totalTokens: typeof record.totalTokens === "number" ? record.totalTokens : undefined,
  };
}

function splitProviderModel(modelId: string | undefined): { provider?: string; modelId?: string } {
  if (!modelId) return {};
  const slash = modelId.indexOf("/");
  if (slash <= 0) return { modelId };
  return { provider: modelId.slice(0, slash), modelId: modelId.slice(slash + 1) };
}

function readPiSettings(agentDir: string): { defaultProvider?: string; defaultModel?: string } {
  const settingsPath = join(agentDir, "settings.json");
  if (!existsSync(settingsPath)) return {};
  try {
    const settings = JSON.parse(readFileSync(settingsPath, "utf-8")) as Record<string, unknown>;
    return {
      defaultProvider: typeof settings.defaultProvider === "string" ? settings.defaultProvider : undefined,
      defaultModel: typeof settings.defaultModel === "string" ? settings.defaultModel : undefined,
    };
  } catch {
    return {};
  }
}

export type PiProviderCredential = { type: "api_key"; key: string; env?: Record<string, string> };

/**
 * Writes (or, with undefined, removes) a provider's entry in the isolated
 * Pi auth.json through Pi's own AuthStorage, which locks the file and keeps
 * it 0600. Throws when Pi could not persist the change.
 */
export async function setPiProviderCredential(agentDir: string, provider: string, credential: PiProviderCredential | undefined, projectRoot?: string): Promise<void> {
  const modules = await loadPiProviderModules(resolve(projectRoot ?? projectRootFromEnv()));
  const path = join(resolve(agentDir), "auth.json");
  // Pi 0.87 applies 0600 only when it creates the file (auth-storage.ts), so an
  // existing one is narrowed first: a key never goes into a looser file.
  if (existsSync(path)) chmodSync(path, 0o600);
  const storage = modules.AuthStorage.create(path);
  if (credential) await storage.modify(provider, async () => credential);
  else await storage.delete(provider);
}

export type PiApiKeyChange = "stored" | "replaced_sign_in" | "removed" | "not_api_key" | "not_found" | "unreadable";

/** How long a key change waits for Pi's lock on auth.json before it gives up: under the Console proxy's own limit. */
export const PI_AUTH_LOCK_WAIT_MS = 8_000;

/**
 * Sets (or, with undefined, removes) a provider's API key in the isolated Pi
 * auth.json, but only where the provider has an API key or nothing: a sign-in
 * made on the host (OAuth) is never replaced or removed, except that with
 * `replaceSignIn` a key replaces a sign-in (#497: an Admin replacing a Claude
 * subscription sign-in; the caller decides which provider). The read, the check
 * and the write happen under Pi's own lock on the file, the one a token
 * refresh holds, so neither can write over the other. The wait for that
 * lock is bounded (`lockWaitMs`): past it this throws, and nothing is
 * changed. `key` is stored as given: the caller escapes it (Pi resolves
 * auth.json keys as templates). auth.json that is a symlink, or isn't a JSON
 * object, is left alone.
 */
export async function changePiProviderApiKey(agentDir: string, provider: string, key: string | undefined, projectRoot?: string, lockWaitMs = PI_AUTH_LOCK_WAIT_MS, options: { replaceSignIn?: boolean } = {}): Promise<PiApiKeyChange> {
  const modules = await loadPiProviderModules(resolve(projectRoot ?? projectRootFromEnv()));
  const path = join(resolve(agentDir), "auth.json");
  const unsafe = (): boolean => {
    try {
      return !lstatSync(path).isFile();
    } catch (error) {
      return (error as NodeJS.ErrnoException).code !== "ENOENT";
    }
  };
  if (unsafe()) return "unreadable";
  // Pi applies 0600 only when it creates the file, so one that others can read or write is narrowed
  // first. A stricter mode is left as it is.
  if (existsSync(path) && (statSync(path).mode & 0o077) !== 0) chmodSync(path, 0o600);
  return new modules.FileAuthStorageBackend(path).withLockAsync<PiApiKeyChange>(async (content) => {
    if (unsafe()) return { result: "unreadable" };
    let data: Record<string, unknown>;
    try {
      const parsed = content === undefined || !content.trim() ? {} : (JSON.parse(content.replace(/^\uFEFF/, "")) as unknown);
      if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) return { result: "unreadable" };
      data = parsed as Record<string, unknown>;
    } catch {
      return { result: "unreadable" };
    }
    const current = Object.hasOwn(data, provider) ? (data[provider] as { type?: unknown } | undefined) : undefined;
    // A sign-in is replaced only by a key, only when the caller allows it; it is never removed here.
    if (options.replaceSignIn === true && key !== undefined && current !== null && typeof current === "object" && current.type === "oauth") {
      return { result: "replaced_sign_in", next: JSON.stringify({ ...data, [provider]: { type: "api_key", key } }, null, 2) };
    }
    if (current !== undefined && (current === null || typeof current !== "object" || current.type !== "api_key")) return { result: "not_api_key" };
    if (key === undefined) {
      if (current === undefined) return { result: "not_found" };
      const { [provider]: _removed, ...rest } = data;
      return { result: "removed", next: JSON.stringify(rest, null, 2) };
    }
    return { result: "stored", next: JSON.stringify({ ...data, [provider]: { type: "api_key", key } }, null, 2) };
  }, { signal: AbortSignal.timeout(lockWaitMs) });
}

/**
 * A provider's auth.json entry exactly as stored (its key never resolved as
 * a template), or undefined when it has none. Throws when auth.json can't be read.
 */
export async function piProviderCredential(agentDir: string, provider: string): Promise<{ type: string; key?: string; env?: Record<string, string> } | undefined> {
  const path = join(resolve(agentDir), "auth.json");
  if (!existsSync(path)) return undefined;
  const data = JSON.parse(readFileSync(path, "utf-8").replace(/^\uFEFF/, "")) as unknown;
  if (!data || typeof data !== "object" || Array.isArray(data)) throw new Error("the isolated auth.json can't be read");
  const credential = Object.hasOwn(data, provider) ? (data as Record<string, unknown>)[provider] : undefined;
  return credential && typeof credential === "object" ? { ...(credential as { type: string; key?: string; env?: Record<string, string> }) } : undefined;
}

/** The type of a provider's auth.json entry ("api_key", "oauth"), or undefined when it has none. */
export async function piProviderCredentialType(agentDir: string, provider: string): Promise<string | undefined> {
  return (await piProviderCredential(agentDir, provider))?.type;
}

export type PiModelTestResult =
  | { ok: true; model: string; reply: string; latencyMs: number }
  | { ok: false; model?: string; error: string; latencyMs?: number };

/**
 * Takes a provider's own key, header values and secret settings (keys, tokens,
 * the key file's path) out of a text: a provider's error can quote the request.
 */
function providerSecretRedactor(auth: { apiKey?: unknown; headers?: Record<string, unknown>; env?: Record<string, unknown> }): (text: string) => string {
  const secretEnv = Object.entries(auth.env ?? {}).filter(([name]) => /KEY|SECRET|TOKEN|CREDENTIALS|PASSWORD/i.test(name)).map(([, value]) => value);
  const known = [auth.apiKey, ...Object.values(auth.headers ?? {}), ...secretEnv]
    .filter((value): value is string => typeof value === "string" && value.length >= 8)
    .sort((a, b) => b.length - a.length);
  return (text: string) => known.reduce((out, value) => out.split(value).join("[redacted]"), text);
}

/** A background model (#317 phase 2) that isn't registered: the call is never made with another model. */
export class BackgroundModelMissingError extends Error {
  constructor(model: string) {
    super(`${model.slice(0, 200)} isn't a registered model`);
    this.name = "BackgroundModelMissingError";
  }
}

/**
 * A provider's refusal of the request's response_format (a 400, or "unsupported"/"unknown" naming the
 * field): only then is a structured call asked again without it. Any other error, one that mentions a
 * schema included, is the call's failure.
 */
export function refusedResponseFormat(error: string): boolean {
  return /response_format/i.test(error) && /\b400\b|not supported|unsupported|unrecognized|unknown|not allowed|invalid/i.test(error);
}

/** The promise's value, or a failure once the deadline passes (the promise itself is left to settle). */
async function beforeDeadline<T>(promise: Promise<T>, deadline: number, message: string): Promise<T> {
  let timer: NodeJS.Timeout | undefined;
  try {
    return await Promise.race([
      promise,
      new Promise<never>((_, reject) => {
        timer = setTimeout(() => reject(new Error(message)), Math.max(0, deadline - Date.now()));
      }),
    ]);
  } finally {
    if (timer) clearTimeout(timer);
  }
}

/** Models whose provider refused response_format json_schema: asked in the prompt only from then on. */
const STRUCTURED_OUTPUT_REFUSED = new Set<string>();

/** The provider Test's output limit: room for a reasoning model to think before it answers (#303). */
const TEST_MAX_TOKENS = 1024;

export class PiMindStoneProvider implements MindStoneModelProvider {
  readonly id = "pi";
  readonly #projectRoot: string;
  readonly #agentDir: string;
  readonly #defaultProvider?: string;
  readonly #defaultModel?: string;
  #registry?: PiRegistry;
  #runtime?: PiModelRuntime;

  constructor(options: PiMindStoneProviderOptions = {}) {
    this.#projectRoot = resolve(options.projectRoot ?? projectRootFromEnv());
    this.#agentDir = resolve(options.agentDir ?? process.env.PI_CODING_AGENT_DIR ?? join(this.#projectRoot, ".runtime", "pi-agent"));
    guardEnterpriseEndpoints(this.#agentDir);
    this.#defaultProvider = options.defaultProvider;
    this.#defaultModel = options.defaultModel;
  }

  async #load(): Promise<{ runtime: PiModelRuntime; registry: PiRegistry }> {
    if (this.#runtime && this.#registry) return { runtime: this.#runtime, registry: this.#registry };
    const modules = await loadPiProviderModules(this.#projectRoot);
    const authPath = join(this.#agentDir, "auth.json");
    const modelsPath = join(this.#agentDir, "models.json");
    // Only this install's agent dir: a missing models.json means none (null),
    // never Pi's global default. No catalog fetches at run time.
    // Every model call checked against data classification's scope (#324 PR 3); off, unchanged.
    const runtime = guardModelRuntime(await modules.ModelRuntime.create({ authPath, modelsPath: existsSync(modelsPath) ? modelsPath : null, allowModelNetwork: false }));
    const registry = new modules.ModelRegistry(runtime);
    this.#runtime = runtime;
    this.#registry = registry;
    return { runtime, registry };
  }

  async listModels(): Promise<MindStoneModelInfo[]> {
    const { registry } = await this.#load();
    return registry.getAll().map(toModelInfo);
  }

  async listAvailableModels(): Promise<MindStoneModelInfo[]> {
    const { registry } = await this.#load();
    return registry.getAvailable().map(toModelInfo);
  }

  async listProviders(): Promise<MindStoneProviderInfo[]> {
    const { registry } = await this.#load();
    const all = registry.getAll();
    const available = registry.getAvailable();
    const providers = [...new Set(all.map((model) => model.provider))].sort((a, b) => registry.getProviderDisplayName(a).localeCompare(registry.getProviderDisplayName(b)));
    // A provider refused under the stored secret ownership rule is listed as not configured and with nothing
    // available, with the reason and the fix: its refused value can be one Pi's resolver never sees (a stored
    // credential's env). Every other key source refusal is Pi's own to report (its policy and resolver).
    const refused = refusedKeySourceProviders(this.#agentDir);
    return providers.map((provider) => {
      const ownerRefusal = refused.has(provider) ? crossOwnerSecretRefusal(this.#agentDir, provider) : undefined;
      // A refusal at the network (the outbound guard) shows here too, so the list agrees with what is sent.
      const refusal = ownerRefusal ? providerKeySourceRefusal(this.#agentDir, provider) ?? ownerRefusal : sinkRefusalFor(`provider:${provider}`);
      return {
        id: provider,
        name: registry.getProviderDisplayName(provider),
        authStatus: refusal ? { configured: false } : registry.getProviderAuthStatus(provider),
        modelCount: all.filter((model) => model.provider === provider).length,
        availableModelCount: refusal ? 0 : available.filter((model) => model.provider === provider).length,
        ...(refusal ? { refused: refusal } : {}),
      };
    });
  }

  async listModelsForProvider(provider: string): Promise<MindStoneModelInfo[]> {
    const { registry } = await this.#load();
    return registry.getAll().filter((model) => model.provider === provider).map(toModelInfo);
  }

  /** The model an id names in Pi's registry, without any fallback: undefined when the registry doesn't have it. */
  async #explicitPiModel(requestModelId?: string): Promise<PiModel | undefined> {
    const { registry } = await this.#load();
    const settings = readPiSettings(this.#agentDir);
    const parsed = splitProviderModel(requestModelId ?? this.#defaultModel ?? settings.defaultModel);
    const provider = parsed.provider ?? this.#defaultProvider ?? settings.defaultProvider;
    const modelId = parsed.modelId ?? this.#defaultModel ?? settings.defaultModel;
    return provider && modelId ? registry.find(provider, modelId) : undefined;
  }

  /** Whether a turn naming this id runs on exactly that model (#638): the lookup a turn makes before any fallback. */
  async knowsModel(modelId: string): Promise<boolean> {
    return Boolean(await this.#explicitPiModel(modelId));
  }

  async #resolvePiModel(requestModelId?: string): Promise<PiModel> {
    const { registry } = await this.#load();
    const settings = readPiSettings(this.#agentDir);
    const explicit = await this.#explicitPiModel(requestModelId);
    if (explicit) return explicit;
    // As in the session executor: the configured default before "first available", logged (#126 J11).
    if (requestModelId !== undefined && (this.#defaultModel ?? settings.defaultModel) && requestModelId !== (this.#defaultModel ?? settings.defaultModel)) {
      console.warn(`[mindstone] Pi has no model "${requestModelId}"; using the configured default`);
      return this.#resolvePiModel(undefined);
    }
    // Provider key sources (GHSA-95v5-rhf2-g45c): never a refused provider's model.
    const refused = refusedKeySourceProviders(this.#agentDir);
    const available = registry.getAvailable().filter((model) => !refused.has(model.provider));
    if (available.length > 0) {
      console.warn(`[mindstone] no configured Pi model resolved; using the first available one, ${available[0].provider}/${available[0].id}`);
      return available[0];
    }
    throw new Error("No isolated Pi model is available/configured for MindStone-Agent routing");
  }

  /**
   * One short completion against exactly this provider and model (never a
   * fallback model), for the Console's live Test. A reply with no text is a
   * failed Test, as it is a failed chat turn (#303).
   */
  async testModel(provider: string, modelId: string, timeoutMs: number): Promise<PiModelTestResult> {
    const { runtime, registry } = await this.#load();
    const piModel = registry.find(provider, modelId);
    if (!piModel) return { ok: false, error: `${provider}/${modelId} isn't a registered model` };
    const id = `${provider}/${modelId}`;
    // Provider key sources (GHSA-95v5-rhf2-g45c): a provider refused for its key or header values says so, before any call.
    const refusal = providerKeySourceRefusal(this.#agentDir, provider, modelId);
    if (refusal) return { ok: false, model: id, error: refusal };
    const auth = await registry.getApiKeyAndHeaders(piModel);
    if (!auth.ok) return { ok: false, model: id, error: auth.error };
    // A provider's error can quote the request; its own key, header values
    // and secret settings (keys, tokens, the key file's path) are never shown.
    const redact = providerSecretRedactor(auth);
    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), timeoutMs);
    const started = Date.now();
    try {
      // The runtime resolves the provider's key, headers and settings itself, as a chat does.
      const assistant = await runtime.completeSimple(piModel, {
        messages: [{ role: "user", content: "Reply with the single word: ready", timestamp: Date.now() }],
        tools: [],
      }, {
        signal: controller.signal,
        // Room for a reasoning model to think before it answers: its reasoning counts against this (#303 review).
        maxTokens: TEST_MAX_TOKENS,
      });
      const latencyMs = Date.now() - started;
      recordPiModelCall(piModel, assistant, "provider_test", { sent: ["Reply with the single word: ready"], startedAt: started });
      const record = (assistant ?? {}) as { stopReason?: unknown; errorMessage?: unknown };
      if (record.stopReason === "error" || record.stopReason === "aborted") {
        const error = controller.signal.aborted ? `no answer within ${Math.round(timeoutMs / 1000)} s` : typeof record.errorMessage === "string" && record.errorMessage ? record.errorMessage : "the model returned an error";
        return { ok: false, model: id, error: redact(error), latencyMs };
      }
      const reply = textFromAssistantMessage(assistant).trim();
      // A model that finished and wrote no text (an empty or blank reply, or
      // reasoning only) gave no answer: the Test fails in chat's words (#260, #303). Two cases say
      // more: a model that reasoned until the Test's token limit, and one that called a tool.
      if (!reply) {
        const content = (assistant as { content?: unknown } | undefined)?.content;
        const reasoned = Array.isArray(content) && content.some((part) => (part as { type?: unknown } | null)?.type === "thinking");
        const error = record.stopReason === "length" && reasoned
          ? `the model was still reasoning when the test's ${TEST_MAX_TOKENS.toLocaleString("en-US")}-token limit was reached, so it wrote no answer; it may answer in chat, where the limit is the model's own`
          : record.stopReason === "toolUse"
            ? "the model called a tool instead of answering"
            : new PiSessionModelNoTextError(typeof record.stopReason === "string" ? record.stopReason : undefined).message;
        return { ok: false, model: id, error, latencyMs };
      }
      return { ok: true, model: id, reply: redact(reply).slice(0, 200), latencyMs };
    } catch (error) {
      return { ok: false, model: id, error: controller.signal.aborted ? `no answer within ${Math.round(timeoutMs / 1000)} s` : redact(error instanceof Error ? error.message : String(error)), latencyMs: Date.now() - started };
    } finally {
      clearTimeout(timer);
    }
  }

  /**
   * A provider's API key as Pi resolves it for a call, with the provider key
   * source policy applied (a refused provider gets its refusal, never a key),
   * for the gateway's own lookups to that provider (#498). The key is never
   * logged; a refusal names the field, not the value.
   */
  async providerApiKey(provider: string): Promise<{ ok: true; apiKey?: string; baseUrl?: string } | { ok: false; error: string }> {
    const { registry } = await this.#load();
    const piModel = registry.getAll().find((model) => model.provider === provider);
    if (!piModel) return { ok: false, error: `${provider} has no registered model` };
    const refusal = providerKeySourceRefusal(this.#agentDir, provider, piModel.id);
    if (refusal) return { ok: false, error: refusal };
    const auth = await registry.getApiKeyAndHeaders(piModel);
    if (!auth.ok) return { ok: false, error: auth.error };
    return { ok: true, ...(auth.apiKey ? { apiKey: auth.apiKey } : {}), ...(auth.baseUrl ? { baseUrl: auth.baseUrl } : {}) };
  }

  /**
   * One short answer to one prompt from the routing model, with no tools, no
   * session and nothing stored: a conversation title (#205). The model is
   * resolved as a chat's is (the named one, else the configured default).
   */
  async completeBrief(input: { modelId?: string; system: string; user: string; maxTokens: number; timeoutMs: number; signal?: AbortSignal }): Promise<{ text: string; model: string; usage: MindStoneChatResult["usage"] }> {
    const { runtime, registry } = await this.#load();
    const piModel = await this.#resolvePiModel(input.modelId);
    // Provider key sources (GHSA-95v5-rhf2-g45c): a provider refused for its key or header values says so, before any call.
    const refusal = providerKeySourceRefusal(this.#agentDir, piModel.provider, piModel.id);
    if (refusal) throw new Error(refusal);
    const auth = await registry.getApiKeyAndHeaders(piModel);
    if (!auth.ok) throw new Error(auth.error);
    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), input.timeoutMs);
    // The caller's own stop (its client went away) ends the call too.
    const stop = () => controller.abort();
    if (input.signal?.aborted) controller.abort();
    input.signal?.addEventListener("abort", stop, { once: true });
    const started = Date.now();
    try {
      const assistant = await runtime.completeSimple(piModel, {
        systemPrompt: input.system,
        messages: [{ role: "user", content: input.user, timestamp: Date.now() }],
        tools: [],
      }, {
        signal: controller.signal,
        maxTokens: input.maxTokens,
        // The conversation's text is in the prompt, so its media-placeholder tokens go out neutralized (#549).
        onPayload: (payload: unknown, model: unknown) => neutralizeProviderPayload(payload, model),
      });
      // The caller names the purpose (a title, a summary) with withUsagePurpose.
      recordPiModelCall(piModel, assistant, "summary", { sent: [input.system, input.user], startedAt: started });
      const record = (assistant ?? {}) as { stopReason?: unknown };
      if (record.stopReason === "error" || record.stopReason === "aborted") {
        throw new Error(controller.signal.aborted ? `no answer within ${Math.round(input.timeoutMs / 1000)} s` : "the model returned an error");
      }
      return { text: textFromAssistantMessage(assistant), model: `${piModel.provider}/${piModel.id}`, usage: usageFromAssistantMessage(assistant) };
    } finally {
      clearTimeout(timer);
      input.signal?.removeEventListener("abort", stop);
    }
  }

  /**
   * One answer from exactly the named model (provider/model), never a fallback (#317 phase 2): the
   * background decision model and writer. A model that isn't registered throws BackgroundModelMissingError,
   * so a missing model is a failure the caller backs off from, not a silent call to the chat model.
   * With `jsonSchema`, a model on the OpenAI chat-completions API is asked for structured output
   * (response_format json_schema, strict); a provider that refuses it is asked once more without
   * it, and not asked with it again while the gateway runs. Every other API is asked in the
   * prompt only, so the caller always validates the answer itself. No retries otherwise: Pi's
   * OpenAI client is called with maxRetries 0.
   */
  async completeExact(input: {
    model: string;
    system: string;
    user: string;
    maxTokens: number;
    timeoutMs: number;
    jsonSchema?: { name: string; schema: Record<string, unknown> };
  }): Promise<{ text: string; model: string; usage: MindStoneChatResult["usage"]; structured: boolean }> {
    // One deadline for the whole call: loading the registry and resolving the key (an OAuth refresh
    // can be a network call) count against it, as the model's answer does.
    const deadline = Date.now() + input.timeoutMs;
    const late = `no answer within ${Math.round(input.timeoutMs / 1000)} s`;
    const setup = await beforeDeadline((async () => {
      const { runtime, registry } = await this.#load();
      const slash = input.model.indexOf("/");
      const piModel = slash > 0 ? registry.find(input.model.slice(0, slash), input.model.slice(slash + 1)) : undefined;
      if (!piModel) throw new BackgroundModelMissingError(input.model);
      // Provider key sources (GHSA-95v5-rhf2-g45c): a provider refused for its key or header values says so, before any call.
      const refusal = providerKeySourceRefusal(this.#agentDir, piModel.provider, piModel.id);
      if (refusal) throw new Error(refusal);
      const auth = await registry.getApiKeyAndHeaders(piModel);
      if (!auth.ok) throw new Error(auth.error);
      return { runtime, piModel, auth };
    })(), deadline, late);
    const { runtime, piModel, auth } = setup;
    const redact = providerSecretRedactor(auth);
    const id = `${piModel.provider}/${piModel.id}`;
    const call = async (structured: boolean) => {
      const controller = new AbortController();
      const timer = setTimeout(() => controller.abort(), Math.max(0, deadline - Date.now()));
      const started = Date.now();
      try {
        const assistant = await runtime.completeSimple(piModel, {
          systemPrompt: input.system,
          messages: [{ role: "user", content: input.user, timestamp: Date.now() }],
          tools: [],
        }, {
          signal: controller.signal,
          maxTokens: input.maxTokens,
          // The owner's turn is in the prompt, so its media-placeholder tokens go out neutralized (#549).
          // The response schema is added after, so it is sent as given.
          onPayload: (payload: unknown, model: unknown) => {
            const neutralized = neutralizeProviderPayload(payload, model);
            return structured && input.jsonSchema && neutralized && typeof neutralized === "object"
              ? { ...(neutralized as Record<string, unknown>), response_format: { type: "json_schema", json_schema: { name: input.jsonSchema.name, strict: true, schema: input.jsonSchema.schema } } }
              : neutralized;
          },
        });
        // The caller names the purpose (the decision, the writer) with withUsagePurpose.
        recordPiModelCall(piModel, assistant, "memory_decision", { sent: [input.system, input.user], startedAt: started });
        const record = (assistant ?? {}) as { stopReason?: unknown; errorMessage?: unknown };
        if (record.stopReason === "error" || record.stopReason === "aborted") {
          const why = controller.signal.aborted ? late : typeof record.errorMessage === "string" && record.errorMessage ? record.errorMessage : "the model returned an error";
          return { ok: false as const, error: redact(why).slice(0, 300), timedOut: controller.signal.aborted };
        }
        return { ok: true as const, text: textFromAssistantMessage(assistant), usage: usageFromAssistantMessage(assistant) };
      } catch (error) {
        return { ok: false as const, error: controller.signal.aborted ? late : redact(error instanceof Error ? error.message : String(error)).slice(0, 300), timedOut: controller.signal.aborted };
      } finally {
        clearTimeout(timer);
      }
    };
    const structured = Boolean(input.jsonSchema) && piModel.api === "openai-completions" && !STRUCTURED_OUTPUT_REFUSED.has(id);
    let answer = await call(structured);
    if (!answer.ok && structured && !answer.timedOut && refusedResponseFormat(answer.error)) {
      STRUCTURED_OUTPUT_REFUSED.add(id);
      console.warn(`[mindstone] ${id} refused structured output; asking without it, and in the prompt only from now on`);
      answer = await call(false);
      if (answer.ok) return { text: answer.text, model: id, usage: answer.usage, structured: false };
    }
    if (!answer.ok) throw new Error(answer.error);
    return { text: answer.text, model: id, usage: answer.usage, structured };
  }

  /** Whether exactly this provider/model is registered (doctor's check on the background writer, #317). */
  async hasModel(name: string): Promise<boolean> {
    const slash = name.indexOf("/");
    if (slash <= 0) return false;
    const { registry } = await this.#load();
    return Boolean(registry.find(name.slice(0, slash), name.slice(slash + 1)));
  }

  async completeChat(request: MindStoneChatRequest): Promise<MindStoneChatResult> {
    const { runtime, registry } = await this.#load();
    const piModel = await this.#resolvePiModel(request.model.id);
    // Data classification's last check (#324 PR 2): the model actually resolved (an unknown id falls
    // back to the default), before anything is sent.
    const classificationCheck = request.metadata?.[CLASSIFICATION_MODEL_CHECK_METADATA_KEY];
    if (typeof classificationCheck === "function") (classificationCheck as ClassificationModelCheck)({ model: `${piModel.provider}/${piModel.id}`, rewound: false });
    // Checked first for a clear error; the runtime resolves the same auth for the call.
    // Provider key sources (GHSA-95v5-rhf2-g45c): a provider refused for its key or header values says so, before any call.
    // Said to the owner as a failed model call, as the session route says it, and before the missing-key check:
    // a refused variable is not a missing one, and naming it as one would ask for the variable the rule forbids.
    const refusal = providerKeySourceRefusal(this.#agentDir, piModel.provider, piModel.id);
    if (refusal) throw new PiSessionModelCallFailedError(refusal);
    // A provider with no usable key is said to the owner, naming the provider and the variable to set, as the session route says it.
    const configured = registry.hasConfiguredAuth ? registry.hasConfiguredAuth(piModel) : registry.getAvailable().some((model) => model.provider === piModel.provider && model.id === piModel.id);
    const missingKey = providerMissingKeyMessage(this.#agentDir, piModel.provider, piModel.id, configured);
    if (missingKey) throw new PiSessionModelCallFailedError(missingKey);
    // Any other reason Pi can't make the request (a header's variable unset, a failed sign-in refresh) is said in Pi's words,
    // without the text of a key command that failed.
    const auth = await registry.getApiKeyAndHeaders(piModel);
    if (!auth.ok) throw new PiSessionModelCallFailedError(withoutKeyCommandText(auth.error));

    // Pi's Context takes system text as systemPrompt (it folds it into a leading
    // system message). Recall, identity, invariants, the memory index and the
    // handoff arrive here as system messages and are lifted into it, in order.
    // Assistant history must be a full AssistantMessage (content blocks,
    // api/provider/model, usage): a bare { role, content: string } makes the
    // request fail inside Pi, which surfaced as an empty reply.
    const now = Date.now();
    const systemParts: string[] = [];
    const messages: unknown[] = [];
    // The newest user message's images (#228): given to a model that reads them, else described by
    // the vision model, else a note that says they can't be seen and where a vision model is set.
    const lastUser = request.messages.map((message) => message.role).lastIndexOf("user");
    const imagesRequest = turnImagesRequestFromMetadata(request.metadata);
    // No session prepares images on this route, so they are prepared here as a session would (resized, Pi's notes).
    const processImage = imagesRequest?.images.some((image) => image.ok) ? await loadPiImageProcessor(this.#projectRoot) : undefined;
    for (const [index, message] of request.messages.entries()) {
      const text = message.text ?? (typeof message.content === "string" ? message.content : JSON.stringify(message.content ?? ""));
      if (index === lastUser) {
        const turn = await prepareTurnImages({
          text,
          request: imagesRequest,
          modelReadsImages: modelReadsImages(piModel),
          describe: visionModelDescriber({ runtime: runtime as never, registry, visionModel: imagesRequest?.visionModel, signal: request.signal, refusal: (provider) => providerKeySourceRefusal(this.#agentDir, provider), ...(processImage ? { processImage } : {}) }),
          ...(processImage ? { normalize: piImageNormalizer(processImage, piModel) } : {}),
        });
        messages.push({ role: "user", content: turn.images.length > 0 ? [{ type: "text", text: turn.text }, ...turn.images] : turn.text, timestamp: now });
        continue;
      }
      if (message.role === "system") {
        if (text) systemParts.push(text);
      } else if (message.role === "assistant") {
        messages.push({
          role: "assistant",
          content: [{ type: "text", text }],
          api: piModel.api,
          provider: piModel.provider,
          model: piModel.id,
          usage: EMPTY_USAGE,
          stopReason: "stop",
          timestamp: now,
        });
      } else {
        messages.push({ role: "user", content: text, timestamp: now });
      }
    }
    const context = { ...(systemParts.length > 0 ? { systemPrompt: systemParts.join("\n\n") } : {}), messages, tools: [] };
    const started = Date.now();
    const assistant = await runtime.completeSimple(piModel, context, {
      signal: request.signal,
      sessionId: request.sessionKey,
      // Media-placeholder tokens go out neutralized as on the session route (guardPiSessionProviderPayloads):
      // both shapes with an image, DeepSeek's form to a DeepSeek model without one (#549).
      onPayload: (payload: unknown, model: unknown) => neutralizeProviderPayload(payload, model),
    });
    // Pi reports provider failures as a message with stopReason "error" rather
    // than throwing. Passing that through as an empty reply hides the failure.
    // A provider's error can quote the request, so its own key, header values
    // and secret settings are taken out, as in testModel. A request stopped in
    // flight ("aborted") is not a provider failure and is returned as before.
    recordPiModelCall(piModel, assistant, "chat_reply", { sent: [...systemParts, ...request.messages.map((message) => message.text ?? "")], startedAt: started });
    const failure = assistant as { stopReason?: string; errorMessage?: string };
    if (failure?.stopReason === "error") {
      throw new Error(`Pi provider request failed: ${providerSecretRedactor(auth)(failure.errorMessage ?? "unknown error")}`);
    }

    return {
      role: "assistant",
      text: textFromAssistantMessage(assistant),
      model: toModelInfo(piModel),
      usage: usageFromAssistantMessage(assistant),
      raw: assistant,
    };
  }
}

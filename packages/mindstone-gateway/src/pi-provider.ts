import { chmodSync, existsSync, lstatSync, readFileSync, statSync } from "node:fs";
import { join, resolve } from "node:path";
import { pathToFileURL } from "node:url";
import { guardEnterpriseEndpoints } from "./enterprise-redirect-guard.js";
import type { MindStoneChatRequest, MindStoneChatResult, MindStoneModelInfo, MindStoneModelProvider, MindStoneProviderInfo } from "@mindstone-agent/core";

type PiModel = {
  id: string;
  name: string;
  api: string;
  provider: string;
  contextWindow: number;
  maxTokens: number;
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
  };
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

export type PiApiKeyChange = "stored" | "removed" | "not_api_key" | "host_made" | "not_found" | "unreadable";

/** How long a key change waits for Pi's lock on auth.json before it gives up: under the Console proxy's own limit. */
export const PI_AUTH_LOCK_WAIT_MS = 8_000;

/**
 * The mark on an auth.json API-key entry that changePiProviderApiKey wrote.
 * Pi reads an entry's `type`, `key` and `env` and ignores any other field, and
 * it keeps other providers' entries as they are when it writes one. An entry
 * written on the host (`mindstone auth login`, Pi's own login, an editor) has
 * no mark.
 */
export const PI_ADMIN_API_KEY_MARK = "mindstone-admin-api";

/** Whether an auth.json entry is an API key that changePiProviderApiKey stored. */
export function isAdminApiKeyEntry(entry: unknown): boolean {
  if (!entry || typeof entry !== "object" || Array.isArray(entry)) return false;
  const record = entry as { type?: unknown; managedBy?: unknown };
  return record.type === "api_key" && record.managedBy === PI_ADMIN_API_KEY_MARK;
}

/** Whether auth.json is something other than a regular file (a symlink, a directory) or can't be looked at. A missing one is not. */
function authFileUnsafe(path: string): boolean {
  try {
    return !lstatSync(path).isFile();
  } catch (error) {
    return (error as NodeJS.ErrnoException).code !== "ENOENT";
  }
}

/** auth.json's content as an object (none or blank is an empty one), or undefined when it isn't a JSON object. */
function parseAuthJson(content: string | undefined): Record<string, unknown> | undefined {
  try {
    const parsed = content === undefined || !content.trim() ? {} : (JSON.parse(content.replace(/^\uFEFF/, "")) as unknown);
    if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) return undefined;
    return parsed as Record<string, unknown>;
  } catch {
    return undefined;
  }
}

/**
 * Sets (or, with undefined, removes) a provider's API key in the isolated Pi
 * auth.json, but only where the provider has nothing or an API key this
 * function stored (PI_ADMIN_API_KEY_MARK): a sign-in made on the host (OAuth)
 * and an API key put there on the host are never replaced or removed. The
 * read, the check and the write happen under Pi's own lock on the file, the
 * one a token refresh holds, so neither can write over the other. The wait
 * for that lock is bounded (`lockWaitMs`): past it this throws, and nothing
 * is changed. `key` is stored as given: the caller escapes it (Pi resolves
 * auth.json keys as templates). auth.json that is a symlink, or isn't a JSON
 * object, is left alone. A change that is refused leaves the file as it was,
 * its mode included, and a removal with no auth.json creates none. One
 * exception: Pi's lock creates an empty auth.json when there is none, so
 * storing a key that gives up waiting for the lock can leave that empty file.
 */
export async function changePiProviderApiKey(agentDir: string, provider: string, key: string | undefined, projectRoot?: string, lockWaitMs = PI_AUTH_LOCK_WAIT_MS): Promise<PiApiKeyChange> {
  const modules = await loadPiProviderModules(resolve(projectRoot ?? projectRootFromEnv()));
  const path = join(resolve(agentDir), "auth.json");
  if (authFileUnsafe(path)) return "unreadable";
  // Pi's lock creates auth.json (and its folder) when there is none. A removal
  // has nothing to remove then, so it is answered before the lock.
  if (key === undefined && !existsSync(path)) return "not_found";
  return new modules.FileAuthStorageBackend(path).withLockAsync<PiApiKeyChange>(async (content) => {
    if (authFileUnsafe(path)) return { result: "unreadable" };
    const data = parseAuthJson(content);
    if (!data) return { result: "unreadable" };
    const current = Object.hasOwn(data, provider) ? (data[provider] as { type?: unknown } | undefined) : undefined;
    if (current !== undefined && (current === null || typeof current !== "object" || current.type !== "api_key")) return { result: "not_api_key" };
    if (current !== undefined && !isAdminApiKeyEntry(current)) return { result: "host_made" };
    if (key === undefined && current === undefined) return { result: "not_found" };
    // Pi applies 0600 only when it creates the file, so one that others can read or write is narrowed
    // before the write. A stricter mode is left as it is, and so is the file of a refused change.
    if ((statSync(path).mode & 0o077) !== 0) chmodSync(path, 0o600);
    if (key === undefined) {
      const { [provider]: _removed, ...rest } = data;
      return { result: "removed", next: JSON.stringify(rest, null, 2) };
    }
    return { result: "stored", next: JSON.stringify({ ...data, [provider]: { type: "api_key", key, managedBy: PI_ADMIN_API_KEY_MARK } }, null, 2) };
  }, { signal: AbortSignal.timeout(lockWaitMs) });
}

/** `type` is the removed entry's own ("api_key", "oauth"), when it had one. */
export type PiProviderEntryRemoval = { result: "removed" | "not_found" | "unreadable"; type?: string };

/**
 * Removes a provider's entry from the isolated Pi auth.json, whoever stored it
 * and whatever its type: the host's own command (`mindstone auth remove`).
 * The admin API never calls this. The read and the write happen under Pi's
 * own lock on the file, with the same bounded wait as changePiProviderApiKey
 * (past it this throws). With no auth.json, or no entry for the provider, the
 * answer is "not_found" and nothing is created or written. auth.json that is
 * a symlink, or isn't a JSON object, is left alone ("unreadable"). The other
 * providers' entries are kept as they are.
 */
export async function removePiProviderEntry(agentDir: string, provider: string, projectRoot?: string, lockWaitMs = PI_AUTH_LOCK_WAIT_MS): Promise<PiProviderEntryRemoval> {
  const path = join(resolve(agentDir), "auth.json");
  if (authFileUnsafe(path)) return { result: "unreadable" };
  // Before the lock, which would create the file.
  if (!existsSync(path)) return { result: "not_found" };
  const modules = await loadPiProviderModules(resolve(projectRoot ?? projectRootFromEnv()));
  return new modules.FileAuthStorageBackend(path).withLockAsync<PiProviderEntryRemoval>(async (content) => {
    if (authFileUnsafe(path)) return { result: { result: "unreadable" } };
    const data = parseAuthJson(content);
    if (!data) return { result: { result: "unreadable" } };
    if (!Object.hasOwn(data, provider)) return { result: { result: "not_found" } };
    const entry = data[provider] as { type?: unknown } | null;
    if ((statSync(path).mode & 0o077) !== 0) chmodSync(path, 0o600);
    const { [provider]: _removed, ...rest } = data;
    return {
      result: { result: "removed", ...(entry && typeof entry === "object" && typeof entry.type === "string" ? { type: entry.type } : {}) },
      next: JSON.stringify(rest, null, 2),
    };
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
    const runtime = await modules.ModelRuntime.create({ authPath, modelsPath: existsSync(modelsPath) ? modelsPath : null, allowModelNetwork: false });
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
    return providers.map((provider) => ({
      id: provider,
      name: registry.getProviderDisplayName(provider),
      authStatus: registry.getProviderAuthStatus(provider),
      modelCount: all.filter((model) => model.provider === provider).length,
      availableModelCount: available.filter((model) => model.provider === provider).length,
    }));
  }

  async listModelsForProvider(provider: string): Promise<MindStoneModelInfo[]> {
    const { registry } = await this.#load();
    return registry.getAll().filter((model) => model.provider === provider).map(toModelInfo);
  }

  async #resolvePiModel(requestModelId?: string): Promise<PiModel> {
    const { registry } = await this.#load();
    const settings = readPiSettings(this.#agentDir);
    const parsed = splitProviderModel(requestModelId ?? this.#defaultModel ?? settings.defaultModel);
    const provider = parsed.provider ?? this.#defaultProvider ?? settings.defaultProvider;
    const modelId = parsed.modelId ?? this.#defaultModel ?? settings.defaultModel;
    const explicit = provider && modelId ? registry.find(provider, modelId) : undefined;
    if (explicit) return explicit;
    // As in the session executor: the configured default before "first available", logged (#126 J11).
    if (requestModelId !== undefined && (this.#defaultModel ?? settings.defaultModel) && requestModelId !== (this.#defaultModel ?? settings.defaultModel)) {
      console.warn(`[mindstone] Pi has no model "${requestModelId}"; using the configured default`);
      return this.#resolvePiModel(undefined);
    }
    const available = registry.getAvailable();
    if (available.length > 0) {
      console.warn(`[mindstone] no configured Pi model resolved; using the first available one, ${available[0].provider}/${available[0].id}`);
      return available[0];
    }
    throw new Error("No isolated Pi model is available/configured for MindStone-Agent routing");
  }

  /**
   * One short completion against exactly this provider and model (never a
   * fallback model), for the Console's live Test.
   */
  async testModel(provider: string, modelId: string, timeoutMs: number): Promise<PiModelTestResult> {
    const { runtime, registry } = await this.#load();
    const piModel = registry.find(provider, modelId);
    if (!piModel) return { ok: false, error: `${provider}/${modelId} isn't a registered model` };
    const id = `${provider}/${modelId}`;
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
        maxTokens: 64,
      });
      const latencyMs = Date.now() - started;
      const record = (assistant ?? {}) as { stopReason?: unknown; errorMessage?: unknown };
      if (record.stopReason === "error" || record.stopReason === "aborted") {
        const error = controller.signal.aborted ? `no answer within ${Math.round(timeoutMs / 1000)} s` : typeof record.errorMessage === "string" && record.errorMessage ? record.errorMessage : "the model returned an error";
        return { ok: false, model: id, error: redact(error), latencyMs };
      }
      return { ok: true, model: id, reply: redact(textFromAssistantMessage(assistant).trim()).slice(0, 200), latencyMs };
    } catch (error) {
      return { ok: false, model: id, error: controller.signal.aborted ? `no answer within ${Math.round(timeoutMs / 1000)} s` : redact(error instanceof Error ? error.message : String(error)), latencyMs: Date.now() - started };
    } finally {
      clearTimeout(timer);
    }
  }

  /**
   * One short answer to one prompt from the routing model, with no tools, no
   * session and nothing stored: a conversation title (#205). The model is
   * resolved as a chat's is (the named one, else the configured default).
   */
  async completeBrief(input: { modelId?: string; system: string; user: string; maxTokens: number; timeoutMs: number }): Promise<{ text: string; model: string; usage: MindStoneChatResult["usage"] }> {
    const { runtime, registry } = await this.#load();
    const piModel = await this.#resolvePiModel(input.modelId);
    const auth = await registry.getApiKeyAndHeaders(piModel);
    if (!auth.ok) throw new Error(auth.error);
    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), input.timeoutMs);
    try {
      const assistant = await runtime.completeSimple(piModel, {
        systemPrompt: input.system,
        messages: [{ role: "user", content: input.user, timestamp: Date.now() }],
        tools: [],
      }, { signal: controller.signal, maxTokens: input.maxTokens });
      const record = (assistant ?? {}) as { stopReason?: unknown };
      if (record.stopReason === "error" || record.stopReason === "aborted") {
        throw new Error(controller.signal.aborted ? `no answer within ${Math.round(input.timeoutMs / 1000)} s` : "the model returned an error");
      }
      return { text: textFromAssistantMessage(assistant), model: `${piModel.provider}/${piModel.id}`, usage: usageFromAssistantMessage(assistant) };
    } finally {
      clearTimeout(timer);
    }
  }

  async completeChat(request: MindStoneChatRequest): Promise<MindStoneChatResult> {
    const { runtime, registry } = await this.#load();
    const piModel = await this.#resolvePiModel(request.model.id);
    // Checked first for a clear error; the runtime resolves the same auth for the call.
    const auth = await registry.getApiKeyAndHeaders(piModel);
    if (!auth.ok) throw new Error(auth.error);

    // Pi's Context takes system text as systemPrompt (it folds it into a leading
    // system message). Recall, identity, invariants, the memory index and the
    // handoff arrive here as system messages and are lifted into it, in order.
    // Assistant history must be a full AssistantMessage (content blocks,
    // api/provider/model, usage): a bare { role, content: string } makes the
    // request fail inside Pi, which surfaced as an empty reply.
    const now = Date.now();
    const systemParts: string[] = [];
    const messages: unknown[] = [];
    for (const message of request.messages) {
      const text = message.text ?? (typeof message.content === "string" ? message.content : JSON.stringify(message.content ?? ""));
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
    const assistant = await runtime.completeSimple(piModel, context, {
      signal: request.signal,
      sessionId: request.sessionKey,
    });
    // Pi reports provider failures as a message with stopReason "error" rather
    // than throwing. Passing that through as an empty reply hides the failure.
    // A provider's error can quote the request, so its own key, header values
    // and secret settings are taken out, as in testModel. A request stopped in
    // flight ("aborted") is not a provider failure and is returned as before.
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

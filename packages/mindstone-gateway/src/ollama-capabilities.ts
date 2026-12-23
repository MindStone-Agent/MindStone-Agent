/**
 * Which Ollama models read images, recorded at the gateway's start (#296, #498).
 *
 * Registration records each model's `input` from Ollama's own `POST /api/show`
 * (#228). A provider registered before that, or by `mindstone onboard`, has
 * models with no `input`, so a model that reads images is treated as text only
 * and can't be chosen as the vision model. At start, the gateway asks again for
 * those models only, for the Ollama Cloud and local Ollama providers, and records
 * the answers. Nothing is asked when every model has an `input`.
 *
 * - Only models with no `input` are asked, and only that field is written: a
 *   value recorded at registration or set on the host is never replaced, and
 *   models.json is read again at write time, so a change made meanwhile stays.
 * - A failed lookup records nothing: the model is asked again at the next start.
 * - Ollama Cloud is asked only at its fixed address, and with no key: it answers
 *   `/api/show` without one. A model that answers 401 or 403 is asked once more
 *   with the provider's key as Pi resolves it under the provider key source
 *   policy, never with a key that carries a gateway credential; the key is
 *   resolved only then, and never when resolving it would run a command (a `!`
 *   key or header, allowed only by MINDSTONE_ALLOW_PROVIDER_KEY_SOURCES), since
 *   that runs synchronously. A local Ollama is asked only at a local address,
 *   with no key.
 * - Bounded: at most 100 models a provider, 4 seconds a request (a keyed retry
 *   gets its own) and 8 seconds a provider, key lookup included. It runs after
 *   the gateway is listening and never holds a request.
 * - models.json is never rewritten when it doesn't parse or is a link.
 * - The log line has counts only: never a key, an address or a reply.
 */

import { LOCAL_PROVIDER_PRESETS, MODELS_JSON_BUSY, MODELS_JSON_LINK, ollamaChatModelIds, readIsolatedModelsConfig, recordIsolatedModelInputs } from "@mindstone-agent/core";

/** Each lookup's own limit. */
export const START_CHECK_REQUEST_MS = 4_000;
/** Every lookup for one provider together. */
export const START_CHECK_PROVIDER_MS = 8_000;

export type OllamaCapabilityCheckDeps = {
  agentDir: string;
  /** Registration's rule for a local server's host. */
  isLocalHost(hostname: string): boolean;
  /** The provider's key as Pi resolves it, or why it can't be used. */
  providerApiKey(providerId: string): Promise<{ ok: true; apiKey?: string; baseUrl?: string } | { ok: false; error: string }>;
  /** Whether resolving the provider's key or headers would run a command. */
  keyRunsCommand(providerId: string): Promise<boolean>;
  /** Whether a value carries one of the gateway's own credentials. */
  carriesGatewayCredential(value: string): boolean;
  /** The gateway's admin write lock, so this write never interleaves with a registration's. */
  writeLock<T>(work: () => T | Promise<T>): Promise<T>;
  log(line: string): void;
  fetchImpl?: typeof fetch;
};

export type OllamaCapabilityCheckResult = {
  providerId: string;
  /** Models with no `input` when the check started. */
  missing: number;
  recorded: number;
  vision: number;
  /** Recorded only from the keyed retry after a 401 or 403. */
  keyed: number;
  /** Answered, but without "completion" (embedding models): nothing to record. */
  notChat: number;
  /** Why the answers weren't written, in fixed words. */
  notWritten?: string;
  /** Why the key wasn't used when a retry needed it, in fixed words. */
  keyNotUsed?: string;
  /** Why the provider wasn't asked, in fixed words. */
  skipped?: string;
};

const PROVIDERS = ["ollama-cloud", "ollama"] as const;

function trimmed(url: string): string {
  return url.replace(/\/+$/, "");
}

/** The address to ask, and for Ollama Cloud the guarded key for a retry, or why the provider isn't asked. */
function lookupTarget(
  providerId: (typeof PROVIDERS)[number],
  baseUrl: unknown,
  deps: OllamaCapabilityCheckDeps,
  result: OllamaCapabilityCheckResult,
): { baseUrl: string; retryKey?: () => Promise<string | undefined> } | { skipped: string } {
  if (typeof baseUrl !== "string") return { skipped: "no address" };
  if (providerId === "ollama-cloud") {
    // Only Ollama Cloud's own address, as registration fixes it.
    const fixed = LOCAL_PROVIDER_PRESETS["ollama-cloud"].baseUrl;
    if (trimmed(baseUrl) !== fixed) return { skipped: "its address isn't Ollama Cloud's" };
    // The key, for a model that answered 401 or 403 only: every guard applies, and a refused key is never sent.
    const retryKey = async (): Promise<string | undefined> => {
      // A command runs synchronously when Pi resolves it; at start it is never run.
      try {
        if (await deps.keyRunsCommand(providerId)) {
          result.keyNotUsed = "its key is a command, which isn't run at start";
          return undefined;
        }
      } catch {
        result.keyNotUsed = "its key can't be read";
        return undefined;
      }
      let auth: Awaited<ReturnType<OllamaCapabilityCheckDeps["providerApiKey"]>>;
      try {
        auth = await deps.providerApiKey(providerId);
      } catch {
        result.keyNotUsed = "its key can't be read";
        return undefined;
      }
      if (!auth.ok) {
        result.keyNotUsed = "its key source is refused or can't be resolved";
        return undefined;
      }
      if (auth.baseUrl !== undefined && trimmed(auth.baseUrl) !== fixed) {
        result.keyNotUsed = "its key is set for another address";
        return undefined;
      }
      if (!auth.apiKey) {
        result.keyNotUsed = "no key";
        return undefined;
      }
      if (deps.carriesGatewayCredential(auth.apiKey)) {
        result.keyNotUsed = "its key carries a gateway credential";
        return undefined;
      }
      return auth.apiKey;
    };
    return { baseUrl: fixed, retryKey };
  }
  let url: URL;
  try {
    url = new URL(baseUrl);
  } catch {
    return { skipped: "its address isn't a URL" };
  }
  if ((url.protocol !== "http:" && url.protocol !== "https:") || url.username || url.password || url.search || url.hash || !deps.isLocalHost(url.hostname)) {
    return { skipped: "its address isn't a local server's" };
  }
  return { baseUrl: trimmed(baseUrl) };
}

/** Asks about the models with no `input` and records the answers. Never throws. */
export async function recordMissingOllamaCapabilities(deps: OllamaCapabilityCheckDeps): Promise<OllamaCapabilityCheckResult[]> {
  const results: OllamaCapabilityCheckResult[] = [];
  const snapshot = readIsolatedModelsConfig(deps.agentDir);
  if (snapshot.error) {
    deps.log("[mindstone] model capabilities at start: models.json can't be read, so nothing was checked");
    return results;
  }
  for (const providerId of PROVIDERS) {
    const provider = Object.hasOwn(snapshot.config.providers, providerId) ? snapshot.config.providers[providerId] : undefined;
    if (!provider || !Array.isArray(provider.models)) continue;
    const missing = provider.models
      .filter((model) => model && typeof model === "object" && typeof model.id === "string" && model.input === undefined)
      .map((model) => model.id);
    if (missing.length === 0) continue;
    const result: OllamaCapabilityCheckResult = { providerId, missing: missing.length, recorded: 0, vision: 0, keyed: 0, notChat: 0 };
    results.push(result);
    try {
      const target = lookupTarget(providerId, provider.baseUrl, deps, result);
      if ("skipped" in target) {
        result.skipped = target.skipped;
        continue;
      }
      const answer = await ollamaChatModelIds({
        baseUrl: target.baseUrl,
        ids: missing,
        ...(target.retryKey ? { retryKey: target.retryKey } : {}),
        timeoutMs: START_CHECK_PROVIDER_MS,
        requestTimeoutMs: START_CHECK_REQUEST_MS,
        ...(deps.fetchImpl ? { fetchImpl: deps.fetchImpl } : {}),
      });
      // Only answers: a model Ollama answered for with vision reads images, without it text only.
      // A model with no answer is in neither list and keeps no `input`.
      result.notChat = answer.notChat.length;
      const inputs = new Map<string, Array<"text" | "image">>();
      for (const id of answer.vision) inputs.set(id, ["text", "image"]);
      for (const id of answer.noVision) inputs.set(id, ["text"]);
      if (inputs.size === 0) continue;
      let written: ReturnType<typeof recordIsolatedModelInputs>;
      try {
        written = await deps.writeLock(() => recordIsolatedModelInputs(deps.agentDir, providerId, inputs));
      } catch {
        result.notWritten = "models.json can't be written";
        continue;
      }
      if (written.error) {
        result.notWritten = written.error === MODELS_JSON_LINK || written.error === MODELS_JSON_BUSY ? written.error : "models.json can't be read";
        continue;
      }
      result.recorded = written.recorded.length;
      result.vision = written.recorded.filter((id) => answer.vision.includes(id)).length;
      result.keyed = written.recorded.filter((id) => answer.keyed.includes(id)).length;
    } catch {
      result.skipped = result.skipped ?? "the check failed";
    }
  }
  for (const result of results) {
    if (result.skipped) {
      deps.log(`[mindstone] model capabilities at start: ${result.providerId}: ${result.missing} model(s) with no recorded input not asked (${result.skipped})`);
      continue;
    }
    const unset = result.missing - result.recorded - result.notChat;
    deps.log(
      `[mindstone] model capabilities at start: ${result.providerId}: ${result.recorded} of ${result.missing} recorded ` +
        `(${result.vision} read images; ${result.recorded - result.keyed} answered without a key, ${result.keyed} with the key after a 401 or 403)` +
        (result.keyNotUsed ? `; the key wasn't used (${result.keyNotUsed})` : "") +
        (result.notWritten ? `; the answers weren't written (${result.notWritten})` : "") +
        `; ${result.notChat} not chat models (nothing to record)` +
        `; ${unset} unanswered, failed or not written, left unset and asked again at the next start`,
    );
  }
  return results;
}

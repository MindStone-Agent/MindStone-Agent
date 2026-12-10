import type { MindStoneConfig } from "../config/index.js";
import { firstOllamaProvider } from "../decision/model.js";
import { runtimePathsFromEnv } from "../paths/runtime.js";
import { enterpriseEmbeddingEndpoint, isEnterpriseEmbeddingProvider } from "../provider/enterprise.js";
import { ollamaBaseUrl, readIsolatedModelsConfig } from "../provider/local-models.js";
import { estimateUsageTokens, recordModelUsage, withUsagePurpose } from "../usage/attribution.js";

export type MemoryEmbeddingProviderConfig = {
  id: string;
  model: string;
  baseUrl: string;
  apiKey?: string;
  /** Request headers instead of a Bearer apiKey (an enterprise endpoint's: Azure's api-key, a gateway's own). */
  headers?: Record<string, string>;
  /** false: a redirect is an error, so the key and headers only reach baseUrl. */
  followRedirects?: boolean;
  /** Why this provider can't embed (an enterprise provider that isn't registered): every request fails with it. */
  unavailable?: string;
  timeoutMs?: number;
};

export type MemoryEmbeddingProbeResult = {
  providerId: string;
  model: string;
  baseUrl: string;
  dimensions?: number;
  /** What failed, for a person: the address (masked) and the cause (#411). */
  error?: string;
  /** When the embedder answered with an HTTP error: its status, and its own error text (no address in it). */
  httpStatus?: number;
  httpMessage?: string;
};

export interface MemoryEmbeddingProvider {
  id: string;
  model: string;
  embedTexts(texts: string[]): Promise<number[][]>;
}

/**
 * The embedding model a vector comes from, as recorded with each chunk
 * (#140) and each KB's vectors (#151): `<provider id>:<model>`. A chunk
 * embedded by another model (or before this was recorded) is embedded again
 * by the next backfill, and until then recall finds it by its words.
 */
export function memoryEmbeddingSpec(provider: Pick<MemoryEmbeddingProvider, "id" | "model">): string {
  return `${provider.id}:${provider.model}`;
}

function trimTrailingSlash(value: string): string {
  return value.replace(/\/+$/g, "");
}

function envValue(env: NodeJS.ProcessEnv, ...names: string[]): string | undefined {
  for (const name of names) {
    const value = env[name]?.trim();
    if (value) return value;
  }
  return undefined;
}

/** The default Ollama embedding address, used when nothing sets one and no Ollama provider is registered. */
export const DEFAULT_OLLAMA_EMBEDDING_BASE_URL = "http://127.0.0.1:11434/v1";

/**
 * The address of the first local Ollama provider registered in Pi's models.json (the one guided setup's
 * provider step saves), with a server root read as /v1, as OLLAMA_BASE_URL is. Ollama Cloud and ollama.com
 * entries are skipped (firstOllamaProvider). Undefined when there is none, or when models.json can't be read
 * (readIsolatedModelsConfig gives no providers then; it doesn't throw). Read on each call, as the gateway's
 * other readers of models.json do, so a provider changed in the Console applies to the next embed.
 */
function registeredOllamaBaseUrl(config: MindStoneConfig | undefined, env: NodeJS.ProcessEnv): string | undefined {
  const agentDir = config?.routing?.pi?.agentDir ?? runtimePathsFromEnv(env).piAgentDir;
  const found = firstOllamaProvider(readIsolatedModelsConfig(agentDir).config);
  return found ? ollamaBaseUrl({ OLLAMA_BASE_URL: found.baseUrl }) : undefined;
}

/**
 * Where `ollama:` embeddings go (#411), in order: an explicit embedder address (EMBEDDER_BASE_URL,
 * OLLAMA_EMBEDDER_BASE_URL) as given; OLLAMA_BASE_URL as chat reads it (the stack sets it, #171); the first
 * local Ollama provider in Pi's models.json (the one the Console's provider step saves: a native install sets
 * no variable); then DEFAULT_OLLAMA_EMBEDDING_BASE_URL. `hostSet` says whether the gateway host set the address
 * (a variable, or the default): only such an address gets the host's key.
 */
function ollamaEmbeddingTarget(config: MindStoneConfig | undefined, env: NodeJS.ProcessEnv): { baseUrl: string; hostSet: boolean } {
  const fromEnv = envValue(env, "EMBEDDER_BASE_URL", "OLLAMA_EMBEDDER_BASE_URL") ?? (envValue(env, "OLLAMA_BASE_URL") ? ollamaBaseUrl(env) : undefined);
  if (fromEnv) return { baseUrl: fromEnv, hostSet: true };
  const registered = registeredOllamaBaseUrl(config, env);
  return registered ? { baseUrl: registered, hostSet: false } : { baseUrl: DEFAULT_OLLAMA_EMBEDDING_BASE_URL, hostSet: true };
}

export function resolveMemoryEmbeddingProviderConfig(
  config?: MindStoneConfig,
  env: NodeJS.ProcessEnv = process.env,
): MemoryEmbeddingProviderConfig | undefined {
  const spec = config?.memory?.embeddingProvider?.trim() || envValue(env, "MINDSTONE_EMBEDDING_PROVIDER", "EMBEDDING_PROVIDER");
  if (!spec) return undefined;

  const [rawProvider, ...modelParts] = spec.split(":");
  const provider = rawProvider.trim();
  const model = (modelParts.join(":").trim() || envValue(env, "EMBEDDER_MODEL") || "nomic-embed-text");

  if (provider === "ollama") {
    const target = ollamaEmbeddingTarget(config, env);
    return {
      id: provider,
      model,
      baseUrl: trimTrailingSlash(target.baseUrl),
      // A host API key goes only to an address the host set. A saved provider address gets none (a local
      // Ollama's stored key is a placeholder), and a redirect from it isn't followed, so nothing sent to it
      // goes on to another host.
      ...(target.hostSet ? { apiKey: envValue(env, "EMBEDDER_API_KEY", "OLLAMA_API_KEY") } : { followRedirects: false }),
      timeoutMs: Number(envValue(env, "EMBEDDER_TIMEOUT_MS") ?? 10_000),
    };
  }

  if (provider === "openai") {
    return {
      id: provider,
      model,
      baseUrl: trimTrailingSlash(envValue(env, "EMBEDDER_BASE_URL", "OPENAI_BASE_URL") ?? "https://api.openai.com/v1"),
      apiKey: envValue(env, "EMBEDDER_API_KEY", "OPENAI_API_KEY"),
      timeoutMs: Number(envValue(env, "EMBEDDER_TIMEOUT_MS") ?? 10_000),
    };
  }

  if (isEnterpriseEmbeddingProvider(provider)) {
    // A registered enterprise endpoint (#126): its own address and key, never the environment's.
    const agentDir = config?.routing?.pi?.agentDir ?? runtimePathsFromEnv(env).piAgentDir;
    const endpoint = enterpriseEmbeddingEndpoint(agentDir, provider);
    return {
      id: provider,
      model,
      baseUrl: "error" in endpoint ? "" : endpoint.baseUrl,
      ...("error" in endpoint ? { unavailable: endpoint.error } : { headers: endpoint.headers }),
      followRedirects: false,
      timeoutMs: Number(envValue(env, "EMBEDDER_TIMEOUT_MS") ?? 10_000),
    };
  }

  if (provider === "openai-compatible" || provider === "http") {
    return {
      id: provider,
      model,
      baseUrl: trimTrailingSlash(envValue(env, "EMBEDDER_BASE_URL") ?? "http://127.0.0.1:11434/v1"),
      apiKey: envValue(env, "EMBEDDER_API_KEY"),
      timeoutMs: Number(envValue(env, "EMBEDDER_TIMEOUT_MS") ?? 10_000),
    };
  }

  // Treat an unrecognized provider prefix as an OpenAI-compatible provider name so custom local gateways
  // can still be used as long as EMBEDDER_BASE_URL is supplied.
  return {
    id: provider,
    model,
    baseUrl: trimTrailingSlash(envValue(env, "EMBEDDER_BASE_URL") ?? "http://127.0.0.1:11434/v1"),
    apiKey: envValue(env, "EMBEDDER_API_KEY"),
    timeoutMs: Number(envValue(env, "EMBEDDER_TIMEOUT_MS") ?? 10_000),
  };
}

type OpenAiEmbeddingResponse = {
  data?: Array<{ index?: number; embedding?: unknown }>;
  error?: { message?: string };
  usage?: { prompt_tokens?: unknown; total_tokens?: unknown };
};

function validateEmbedding(value: unknown): number[] {
  if (!Array.isArray(value)) throw new Error("embedding response item is not an array");
  const embedding = value.map((entry) => Number(entry));
  if (embedding.length === 0 || embedding.some((entry) => !Number.isFinite(entry))) {
    throw new Error("embedding response contains non-numeric values");
  }
  return embedding;
}

export class OpenAiCompatibleEmbeddingProvider implements MemoryEmbeddingProvider {
  readonly id: string;
  readonly model: string;
  readonly #baseUrl: string;
  readonly #apiKey?: string;
  readonly #headers?: Record<string, string>;
  readonly #followRedirects: boolean;
  readonly #unavailable?: string;
  readonly #timeoutMs: number;

  constructor(config: MemoryEmbeddingProviderConfig) {
    this.id = config.id;
    this.model = config.model;
    this.#baseUrl = trimTrailingSlash(config.baseUrl);
    this.#apiKey = config.apiKey;
    this.#headers = config.headers;
    this.#followRedirects = config.followRedirects !== false;
    this.#unavailable = config.unavailable;
    // A timeout that isn't a positive number (EMBEDDER_TIMEOUT_MS=abc) would abort every request at once.
    this.#timeoutMs = typeof config.timeoutMs === "number" && Number.isFinite(config.timeoutMs) && config.timeoutMs > 0 ? config.timeoutMs : 10_000;
  }

  async embedTexts(texts: string[]): Promise<number[][]> {
    const normalized = texts.map((text) => text.trim()).filter((text) => text.length > 0);
    if (normalized.length === 0) return [];
    // Marked, so a background re-embed can tell an embedder it can't reach from one that refuses the text (#158).
    if (this.#unavailable) throw Object.assign(new Error(this.#unavailable), { unavailable: true });

    const controller = new AbortController();
    const timeout = setTimeout(() => controller.abort(), this.#timeoutMs);
    const started = Date.now();
    try {
      let response: Response;
      try {
        response = await fetch(`${this.#baseUrl}/embeddings`, {
          method: "POST",
          headers: {
            ...this.#headers,
            "content-type": "application/json",
            ...(this.#apiKey ? { authorization: `Bearer ${this.#apiKey}` } : {}),
          },
          body: JSON.stringify({ model: this.model, input: normalized }),
          redirect: this.#followRedirects ? "follow" : "error",
          signal: controller.signal,
        });
      } catch (error) {
        // Not reached: marked, so the re-embed tells it from a reply it can't use (#158 review).
        if (error instanceof Error && error.name !== "AbortError") Object.assign(error, { unavailable: true });
        throw error;
      }
      if (!response.ok) {
        // The status goes with the error (#158): a 429 or a 5xx is the embedder's state, a 400 the text's.
        let message: string | undefined;
        try {
          message = ((await response.json()) as OpenAiEmbeddingResponse).error?.message;
        } catch {
          // Not JSON (a proxy's error page): the status says enough.
        }
        // A 429's Retry-After, in ms, so a re-embed can wait that long (#158 review).
        const retryAfter = response.headers.get("retry-after");
        const seconds = retryAfter === null ? NaN : /^\d+$/.test(retryAfter.trim()) ? Number(retryAfter) : (Date.parse(retryAfter) - Date.now()) / 1000;
        throw Object.assign(new Error(message || `embedding request failed with HTTP ${response.status}`), {
          status: response.status,
          ...(Number.isFinite(seconds) && seconds >= 0 ? { retryAfterMs: Math.round(seconds * 1000) } : {}),
        });
      }
      const body = await response.json() as OpenAiEmbeddingResponse;
      const data = body.data;
      if (!Array.isArray(data) || data.length !== normalized.length) {
        throw new Error(`embedding response returned ${data?.length ?? 0} vectors for ${normalized.length} inputs`);
      }
      // The usage ledger (#323): the provider's count, else an estimate from the text's length (marked so).
      const reported = [body.usage?.prompt_tokens, body.usage?.total_tokens].find((value): value is number => typeof value === "number" && Number.isFinite(value) && value > 0);
      recordModelUsage({
        provider: this.id,
        model: this.model,
        inputTokens: reported ?? estimateUsageTokens(...normalized),
        estimated: reported === undefined,
        durationMs: Date.now() - started,
      }, "memory_embed");
      return [...data]
        .sort((a, b) => (a.index ?? 0) - (b.index ?? 0))
        .map((entry) => validateEmbedding(entry.embedding));
    } finally {
      clearTimeout(timeout);
    }
  }
}

/** What an embedding address that isn't an http(s) URL shows as: nothing of it, since any part could be secret. */
export const UNSHOWN_EMBEDDING_ADDRESS = "(the embedding address, not shown: it isn't an http or https URL)";

/**
 * An embedding address as a person sees it (#411): an http(s) URL with its credentials and its whole query
 * masked and its fragment dropped, cut short past 160 characters; anything else (a scheme left off, another
 * scheme) as UNSHOWN_EMBEDDING_ADDRESS. A saved provider address can't carry credentials, but an
 * EMBEDDER_BASE_URL can.
 */
export function displayEmbeddingUrl(url: string): string {
  let shown: string;
  try {
    const parsed = new URL(url);
    // Only an http(s) address is shown.
    if (parsed.protocol !== "http:" && parsed.protocol !== "https:") return UNSHOWN_EMBEDDING_ADDRESS;
    const userinfo = parsed.username || parsed.password ? "***@" : "";
    // The whole query is masked.
    const query = parsed.search ? "?***" : "";
    parsed.username = "";
    parsed.password = "";
    parsed.search = "";
    parsed.hash = "";
    shown = `${parsed.href.replace("://", `://${userinfo}`)}${query}`;
  } catch {
    return UNSHOWN_EMBEDDING_ADDRESS;
  }
  return shown.length > 160 ? `${shown.slice(0, 159)}…` : shown;
}

/**
 * The parts of an embedding address that may be secret: what comes before its last "@", and its query and
 * fragment, each split into pieces. The probe redacts them wherever they appear in its error.
 */
function addressSecretParts(url: string): string[] {
  const queryAt = url.search(/[?#]/);
  const head = queryAt < 0 ? url : url.slice(0, queryAt);
  const at = head.lastIndexOf("@");
  return [
    ...(at < 0 ? [] : head.slice(0, at).split(/[:/\\]/)),
    ...(queryAt < 0 ? [] : url.slice(queryAt + 1).split(/[?#&=;]/)),
  ];
}

/** Connection errors (the `code` fetch's error carries in its `cause`), in words a person can act on. */
const NETWORK_FAILURES: Record<string, string> = {
  ECONNREFUSED: "connection refused: nothing is listening at that address",
  ENOTFOUND: "the host name doesn't resolve",
  EAI_AGAIN: "the host name couldn't be looked up",
  ETIMEDOUT: "connecting timed out",
  UND_ERR_CONNECT_TIMEOUT: "connecting timed out",
  EHOSTUNREACH: "the host is unreachable",
  ENETUNREACH: "the network is unreachable",
  ECONNRESET: "the server closed the connection",
  EPIPE: "the server closed the connection",
  UND_ERR_SOCKET: "the server closed the connection",
};
const TLS_FAILURE_CODE = /SSL|TLS|CERT|EPROTO|SIGNATURE|ISSUER/i;
// A URL inside an error's text (fetch quotes the address it refused, credentials and all). The lookbehind
// stops a match restarting inside a run of word characters, so the scan stays linear.
const URL_IN_TEXT = /(?<![\w.+-])[a-z][a-z0-9+.-]*:\/\/[^\s'"<>]+/gi;
/** Every URL in a text shown as displayEmbeddingUrl shows it. */
function maskUrlsInText(text: string): string {
  return text.replace(URL_IN_TEXT, (found) => displayEmbeddingUrl(found));
}

/** The first error code in a fetch failure's cause: its own, an AggregateError's (both address families tried), or a nested cause's. */
function failureCode(value: unknown, depth = 0): string | undefined {
  if (!value || typeof value !== "object" || depth > 4) return undefined;
  const cause = value as { code?: unknown; errors?: unknown; cause?: unknown };
  if (typeof cause.code === "string" && cause.code) return cause.code;
  if (Array.isArray(cause.errors)) {
    for (const inner of cause.errors) {
      const code = failureCode(inner, depth + 1);
      if (code) return code;
    }
  }
  return failureCode(cause.cause, depth + 1);
}

/**
 * Why an embed request failed, for a person (#411): the address it went to and the cause, never a bare
 * "fetch failed". A request that got no answer in time names the seconds; an HTTP error names its status and
 * the embedder's own text; a connection that failed names the reason (refused, DNS, TLS, closed) and its code;
 * a reply that came but couldn't be used says so. `url` is shown as given (see displayEmbeddingUrl).
 */
export function describeEmbedFailure(error: unknown, url: string, timeoutMs: number): string {
  const failure = (error ?? {}) as { name?: unknown; status?: unknown; cause?: unknown; unavailable?: unknown };
  if (failure.name === "AbortError" || failure.name === "TimeoutError") {
    return `no answer from ${url} within ${Math.round(timeoutMs / 1000)} s (a model that is still loading can take longer)`;
  }
  const message = maskUrlsInText(error instanceof Error ? error.message : String(error));
  if (typeof failure.status === "number") {
    return message === `embedding request failed with HTTP ${failure.status}`
      ? `${url} answered HTTP ${failure.status}`
      : `${url} answered HTTP ${failure.status} (${message})`;
  }
  // embedTexts marks a request that never got an answer; anything else came after one.
  if (failure.unavailable !== true) return `${url} answered, but the reply couldn't be used (${message})`;
  const cause = failure.cause as { message?: unknown } | undefined;
  const causeMessage = typeof cause?.message === "string" && cause.message ? maskUrlsInText(cause.message) : undefined;
  if (causeMessage === "unexpected redirect") return `${url} answered with a redirect, which isn't followed for this endpoint`;
  const code = failureCode(cause);
  const reason = code && NETWORK_FAILURES[code]
    ? NETWORK_FAILURES[code]
    : code && TLS_FAILURE_CODE.test(code)
      ? "the TLS handshake failed: http and https mixed up, or a certificate problem"
      : causeMessage ?? message;
  return `couldn't reach ${url} (${reason}${code ? `; ${code}` : ""})`;
}

/** Why an embed request failed (#158, #170): the embedder's state, or the text it was sent. */
export type EmbeddingFailureCause = "unavailable" | "rate-limited" | "rejected";

/**
 * Why an embed request failed, from the error the embedding provider threw
 * (#158; shared with the memory re-embed, #170). A 429 is rate-limited; a 5xx,
 * a request timeout, or a key, permission or model the embedder doesn't have
 * is unavailable (nothing about the text); not reached or not answered in
 * time is unavailable too. Anything else, a reply it couldn't use included,
 * is the embedder refusing that text.
 */
export function embeddingFailureCause(error: unknown): EmbeddingFailureCause {
  const { status, unavailable } = (error ?? {}) as { status?: unknown; unavailable?: unknown };
  if (status === 429) return "rate-limited";
  if (typeof status === "number") return status >= 500 || [401, 403, 404, 408].includes(status) ? "unavailable" : "rejected";
  if (unavailable === true) return "unavailable";
  if (error instanceof Error && (error.name === "AbortError" || error.name === "TimeoutError")) return "unavailable";
  return "rejected";
}

export function createMemoryEmbeddingProvider(
  config?: MindStoneConfig,
  env: NodeJS.ProcessEnv = process.env,
  /** A request timeout of its own (KB ingest embeds many entries a request, #125 §5); default EMBEDDER_TIMEOUT_MS or 10 s. */
  options: { timeoutMs?: number } = {},
): MemoryEmbeddingProvider | undefined {
  const resolved = resolveMemoryEmbeddingProviderConfig(config, env);
  if (!resolved) return undefined;
  // Never shorter than the one set for the install (EMBEDDER_TIMEOUT_MS on a slow machine).
  const configured = typeof resolved.timeoutMs === "number" && Number.isFinite(resolved.timeoutMs) ? resolved.timeoutMs : 0;
  return new OpenAiCompatibleEmbeddingProvider(options.timeoutMs ? { ...resolved, timeoutMs: Math.max(configured, options.timeoutMs) } : resolved);
}

/**
 * A turn's embedder (#125 §5): a single text is embedded once however many
 * recall providers ask for it at once, so memory and KB recall share one
 * query embedding. Several texts pass straight through.
 */
export function sharedQueryEmbedder(provider: MemoryEmbeddingProvider | undefined): MemoryEmbeddingProvider | undefined {
  if (!provider) return undefined;
  const pending = new Map<string, Promise<number[][]>>();
  return {
    id: provider.id,
    model: provider.model,
    embedTexts(texts: string[]): Promise<number[][]> {
      if (texts.length !== 1) return provider.embedTexts(texts);
      const key = texts[0];
      let result = pending.get(key);
      if (!result) {
        result = provider.embedTexts(texts);
        pending.set(key, result);
      }
      return result;
    },
  };
}

/**
 * One live embed with the configured provider. `timeoutMs` raises the embed
 * timeout for this probe only (never lowers it): the first embed after a
 * model loads can take longer than a chat's (#140: mxbai-embed-large took
 * about 13 s to load, past the 10 s default).
 */
export async function probeMemoryEmbeddingProvider(
  config?: MindStoneConfig,
  env: NodeJS.ProcessEnv = process.env,
  options: { timeoutMs?: number } = {},
): Promise<MemoryEmbeddingProbeResult | undefined> {
  const resolved = resolveMemoryEmbeddingProviderConfig(config, env);
  if (!resolved) return undefined;
  // A configured timeout that isn't a positive number counts as the default, so the raise still applies.
  const configured = typeof resolved.timeoutMs === "number" && Number.isFinite(resolved.timeoutMs) && resolved.timeoutMs > 0 ? resolved.timeoutMs : 10_000;
  const timeoutMs = Math.max(configured, options.timeoutMs ?? 0);
  try {
    const provider = new OpenAiCompatibleEmbeddingProvider({ ...resolved, timeoutMs });
    const [embedding] = await withUsagePurpose("embed_probe", () => provider.embedTexts(["MindStone embedding health check"]));
    return {
      providerId: resolved.id,
      model: resolved.model,
      baseUrl: resolved.baseUrl,
      dimensions: embedding?.length,
    };
  } catch (error) {
    // A provider's error can quote the request: its key and header values are never shown.
    // The address's own secret parts too.
    const known = [resolved.apiKey, ...Object.values(resolved.headers ?? {}), ...addressSecretParts(resolved.baseUrl)]
      .map((value) => value?.replace(/^Bearer /i, ""))
      .filter((value): value is string => typeof value === "string" && value.length >= 8)
      .sort((a, b) => b.length - a.length);
    const redact = (text: string) => {
      const redacted = known.reduce((result, value) => result.split(value).join("[redacted]"), text);
      // An upstream error is cut short (#140 review).
      return redacted.length > 300 ? `${redacted.slice(0, 300)}…` : redacted;
    };
    const raw = error instanceof Error ? error.message : String(error);
    // The address and the cause (#411); an enterprise endpoint that isn't registered says why as it is.
    const message = resolved.unavailable
      ? maskUrlsInText(raw)
      : describeEmbedFailure(error, displayEmbeddingUrl(`${trimTrailingSlash(resolved.baseUrl)}/embeddings`), timeoutMs);
    const status = (error as { status?: unknown } | undefined)?.status;
    return {
      providerId: resolved.id,
      model: resolved.model,
      baseUrl: resolved.baseUrl,
      error: redact(message),
      ...(typeof status === "number" ? { httpStatus: status, httpMessage: redact(maskUrlsInText(raw)) } : {}),
    };
  }
}

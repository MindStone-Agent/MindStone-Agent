import type { MindStoneConfig } from "../config/index.js";
import { firstOllamaProvider } from "../decision/model.js";
import { runtimePathsFromEnv } from "../paths/runtime.js";
import { enterpriseEmbeddingEndpoint, isEnterpriseEmbeddingProvider } from "../provider/enterprise.js";
import { printableKeySourceText, refusedKeySourceDescription } from "../provider/key-sources.js";
import { crossOwnerCopyMessage, findCrossOwnerSecretCopies } from "../security/secret-owners.js";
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

// OpenAI's own embeddings address, as fetch requests it (the URL parser's form: case, the default port, dot segments).
// An address that won't parse isn't OpenAI's own.
const OPENAI_OWN_EMBEDDINGS_URL = "https://api.openai.com/v1/embeddings";
function isOpenAiOwnEmbeddingsUrl(requested: string): boolean {
  try {
    return new URL(requested).href === OPENAI_OWN_EMBEDDINGS_URL;
  } catch {
    return false;
  }
}

/**
 * For an address memory's OpenAI embedder doesn't count as OpenAI's own: when it is shown as OpenAI's own (a query or
 * fragment isn't shown), a note that those parts make it another address. Empty otherwise.
 */
export function openAiAddressNote(shown: string): string {
  return shown === "https://api.openai.com/v1" || shown === OPENAI_OWN_EMBEDDINGS_URL
    ? " (a query or fragment in the address, which isn't shown, makes it an address other than OpenAI's own)"
    : "";
}

/** Where to set EMBEDDER_API_KEY and EMBEDDER_BASE_URL for the gateway, on the Docker stack and on a native install. */
const NO_KEY_FIX = "on the Docker stack, in gateway.env in the stack's folder (~/.mindstone-stack by default), then run docker compose up -d gateway there; on a native install, as an export line in env.local in the runtime folder (.runtime by default), then restart the gateway.";

/**
 * Why memory's OpenAI embedder sends nothing when OPENAI_BASE_URL is set to an address other than OpenAI's own and
 * EMBEDDER_BASE_URL isn't: every embed (the memory Test, the doctor, indexing, recall) fails with it. Names only, never a value.
 */
export const OPENAI_BASE_URL_NOT_READ = `memory's OpenAI embedder doesn't read OPENAI_BASE_URL, which is set to an address other than OpenAI's own, so nothing is sent. To embed at that address, set it in EMBEDDER_BASE_URL (and its key, if it needs one, in EMBEDDER_API_KEY): ${NO_KEY_FIX} To embed at OpenAI's own address, remove OPENAI_BASE_URL.`;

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
 * (a variable, or the default): only such an address gets EMBEDDER_API_KEY.
 */
function ollamaEmbeddingTarget(config: MindStoneConfig | undefined, env: NodeJS.ProcessEnv): { baseUrl: string; hostSet: boolean } {
  const fromEnv = envValue(env, "EMBEDDER_BASE_URL", "OLLAMA_EMBEDDER_BASE_URL") ?? (envValue(env, "OLLAMA_BASE_URL") ? ollamaBaseUrl(env) : undefined);
  if (fromEnv) return { baseUrl: fromEnv, hostSet: true };
  const registered = registeredOllamaBaseUrl(config, env);
  return registered ? { baseUrl: registered, hostSet: false } : { baseUrl: DEFAULT_OLLAMA_EMBEDDING_BASE_URL, hostSet: true };
}

/**
 * The embedder spec ("<provider>:<model>"): memory.embeddingProvider, else the environment's. A value that isn't
 * text (a hand-edited config) counts as unset, as an empty one does, so no reader of the spec throws on it.
 */
function embeddingSpec(config: MindStoneConfig | undefined, env: NodeJS.ProcessEnv): string | undefined {
  const configured: unknown = config?.memory?.embeddingProvider;
  return (typeof configured === "string" ? configured.trim() : "") || envValue(env, "MINDSTONE_EMBEDDING_PROVIDER", "EMBEDDING_PROVIDER");
}

export function resolveMemoryEmbeddingProviderConfig(
  config?: MindStoneConfig,
  env: NodeJS.ProcessEnv = process.env,
): MemoryEmbeddingProviderConfig | undefined {
  const spec = embeddingSpec(config, env);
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
      // An address the host set gets EMBEDDER_API_KEY, the embedder's own variable, and no other (OLLAMA_API_KEY is
      // Ollama Cloud's). A saved provider address gets none (a local Ollama's stored key is a placeholder), and a
      // redirect from it isn't followed, so nothing sent to it goes on to another host.
      ...(target.hostSet ? { apiKey: envValue(env, "EMBEDDER_API_KEY") } : { followRedirects: false }),
      timeoutMs: Number(envValue(env, "EMBEDDER_TIMEOUT_MS") ?? 10_000),
    };
  }

  if (provider === "openai") {
    // OPENAI_BASE_URL isn't an address for the embedder. Set to another address with no EMBEDDER_BASE_URL, nothing is
    // sent, and every embed says why, rather than going to OpenAI's own address instead.
    const legacy = envValue(env, "OPENAI_BASE_URL");
    if (legacy !== undefined && envValue(env, "EMBEDDER_BASE_URL") === undefined && !isOpenAiOwnEmbeddingsUrl(`${trimTrailingSlash(legacy)}/embeddings`)) {
      return { id: provider, model, baseUrl: "", unavailable: OPENAI_BASE_URL_NOT_READ, timeoutMs: Number(envValue(env, "EMBEDDER_TIMEOUT_MS") ?? 10_000) };
    }
    // EMBEDDER_API_KEY, the embedder's own variable, goes to the address it embeds at; OPENAI_API_KEY only to OpenAI's own.
    // The address comes only from EMBEDDER_BASE_URL.
    const baseUrl = trimTrailingSlash(envValue(env, "EMBEDDER_BASE_URL") ?? "https://api.openai.com/v1");
    const openAiOwn = isOpenAiOwnEmbeddingsUrl(`${baseUrl}/embeddings`);
    return {
      id: provider,
      model,
      baseUrl,
      apiKey: envValue(env, "EMBEDDER_API_KEY") ?? (openAiOwn ? envValue(env, "OPENAI_API_KEY") : undefined),
      timeoutMs: Number(envValue(env, "EMBEDDER_TIMEOUT_MS") ?? 10_000),
    };
  }

  if (isEnterpriseEmbeddingProvider(provider)) {
    // A registered enterprise endpoint (#126): its own address and key, never the environment's. Its key and headers
    // are sent only when none is a copy of a stored secret the endpoint doesn't own (the stored secret ownership
    // rule), and only when the stored secrets can be read.
    const agentDir = config?.routing?.pi?.agentDir ?? runtimePathsFromEnv(env).piAgentDir;
    const endpoint = enterpriseEmbeddingEndpoint(agentDir, provider);
    const ownerRefusal = enterpriseEmbeddingOwnerRefusal(agentDir, runtimePathsFromEnv(env).dataDir, provider);
    const unavailable = "error" in endpoint ? endpoint.error : ownerRefusal;
    return {
      id: provider,
      model,
      baseUrl: unavailable !== undefined || "error" in endpoint ? "" : endpoint.baseUrl,
      ...(unavailable !== undefined || "error" in endpoint ? { unavailable: unavailable ?? "" } : { headers: endpoint.headers }),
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

/**
 * Where memory's `ollama:` embeddings go when the gateway's host set the address (EMBEDDER_BASE_URL,
 * OLLAMA_EMBEDDER_BASE_URL, OLLAMA_BASE_URL, or the default), for the doctor. Undefined for no embedder,
 * another embedder, or a saved provider address.
 */
export function hostSetOllamaEmbeddingAddress(config?: MindStoneConfig, env: NodeJS.ProcessEnv = process.env): string | undefined {
  const spec = embeddingSpec(config, env);
  if (!spec || spec.split(":")[0].trim() !== "ollama") return undefined;
  const target = ollamaEmbeddingTarget(config, env);
  return target.hostSet ? trimTrailingSlash(target.baseUrl) : undefined;
}

/**
 * Memory's `openai:` embedder, for the doctor: `{ refused: true }` when OPENAI_BASE_URL is set to another address and
 * EMBEDDER_BASE_URL isn't (nothing is sent), else the address it embeds at when that isn't OpenAI's own. Undefined for
 * no embedder, another embedder, or OpenAI's own address.
 */
export function openAiEmbeddingAddressElsewhere(config?: MindStoneConfig, env: NodeJS.ProcessEnv = process.env): { refused: true } | { refused: false; baseUrl: string } | undefined {
  const spec = embeddingSpec(config, env);
  if (!spec || spec.split(":")[0].trim() !== "openai") return undefined;
  const resolved = resolveMemoryEmbeddingProviderConfig(config, env);
  if (!resolved) return undefined;
  if (resolved.unavailable === OPENAI_BASE_URL_NOT_READ) return { refused: true };
  return isOpenAiOwnEmbeddingsUrl(`${resolved.baseUrl}/embeddings`) ? undefined : { refused: false, baseUrl: resolved.baseUrl };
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
  readonly #known: string[];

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
    this.#known = knownRequestSecrets(config);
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
        if (!(error instanceof Error) || error.name === "AbortError") throw error;
        // Not reached: marked, so the re-embed tells it from a reply it can't use (#158 review). The error the
        // callers get (the recall index update, the re-embeds, knowledge-base indexing, memory search) is a new
        // one in the memory Test's own wording, with the address shown masked (#411), not fetch's. Its name stays,
        // and of fetch's cause only what describeEmbedFailure reads: the error code and undici's redirect words,
        // on a new cause (fetch's own can hold the whole address, as an invalid URL's input).
        const requested = `${this.#baseUrl}/embeddings`;
        const code = failureCode(error.cause);
        const redirected = (error.cause as { message?: unknown } | undefined)?.message === "unexpected redirect";
        const cause = Object.assign(new Error(redirected ? "unexpected redirect" : "the embed request got no answer"), code ? { code } : {});
        throw Object.assign(new Error(describeEmbedFailure(Object.assign(error, { unavailable: true }), displayEmbeddingUrl(requested), this.#timeoutMs, { credentialsInAddress: hasCredentials(requested) }), { cause }), { name: error.name, unavailable: true });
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
        // The embedder's own answer, as the callers get it: the key, header values and the parts of the address
        // that aren't shown redacted from it, on one line (#411).
        const answer = typeof message === "string" && message ? oneLine(redactKnown(message, this.#known)) : "";
        throw Object.assign(new Error(answer || `embedding request failed with HTTP ${response.status}`), {
          status: response.status,
          ...(Number.isFinite(seconds) && seconds >= 0 ? { retryAfterMs: Math.round(seconds * 1000) } : {}),
        });
      }
      let body: OpenAiEmbeddingResponse;
      try {
        body = await response.json() as OpenAiEmbeddingResponse;
      } catch (error) {
        // A reply that isn't JSON is said in our own words (JSON.parse's message quotes the reply's first
        // characters); the name stays, so it is still a reply that couldn't be used (#411).
        if (error instanceof Error && error.name === "SyntaxError") throw Object.assign(new Error("the reply isn't JSON"), { name: "SyntaxError" });
        throw error;
      }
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

/** Path segments shown as they are; any other segment could be a token and shows as ***. */
const SHOWN_PATH_SEGMENTS = new Set(["v1", "api", "embeddings", "embed", "tags"]);

/**
 * An embedding address as a person sees it (#411), built from its parts: the scheme, host and port; ***@ where
 * it has a user name or password; the path with every segment but v1, api, embeddings, embed and tags shown
 * as ***; never its query or fragment. Anything that isn't an http(s) URL shows as UNSHOWN_EMBEDDING_ADDRESS.
 */
export function displayEmbeddingUrl(url: string): string {
  let parsed: URL;
  try {
    parsed = new URL(url);
  } catch {
    return UNSHOWN_EMBEDDING_ADDRESS;
  }
  if (parsed.protocol !== "http:" && parsed.protocol !== "https:") return UNSHOWN_EMBEDDING_ADDRESS;
  const userinfo = parsed.username || parsed.password ? "***@" : "";
  const path = parsed.pathname.split("/").map((segment) => (segment === "" || SHOWN_PATH_SEGMENTS.has(segment) ? segment : "***")).join("/");
  const shown = `${parsed.protocol}//${userinfo}${parsed.host}${path === "/" ? "" : path}`;
  return shown.length > 160 ? `${shown.slice(0, 159)}…` : shown;
}

/**
 * The parts of an embedding address that aren't shown (user name, password, path segments other than the shown
 * ones, query and fragment, as written and decoded): they are redacted from the embedder's own answer, the one
 * outside text the memory Test shows and the callers of embedTexts get, in case a server repeats what it was sent.
 */
function hiddenAddressParts(url: string): string[] {
  let parsed: URL;
  try {
    parsed = new URL(url);
  } catch {
    return [];
  }
  const decode = (text: string) => {
    try {
      return decodeURIComponent(text);
    } catch {
      return text;
    }
  };
  const parts = [
    parsed.username,
    parsed.password,
    ...parsed.pathname.split("/").filter((segment) => segment && !SHOWN_PATH_SEGMENTS.has(segment)),
    ...`${parsed.search.slice(1)}&${parsed.hash.slice(1)}`.split(/[&=;]/),
  ].filter(Boolean);
  // As written, decoded, and form-decoded (a + is a space in a query value).
  return [...new Set([...parts, ...parts.map(decode), ...parts.map((part) => decode(part.replace(/\+/g, " ")))])];
}

/**
 * What a request sends that an embedder's answer may repeat: the key and header values (8 characters or more)
 * and the parts of the address that aren't shown (4 or more), longest first.
 */
function knownRequestSecrets(config: { apiKey?: string; headers?: Record<string, string>; baseUrl: string }): string[] {
  return [
    ...[config.apiKey, ...Object.values(config.headers ?? {})].map((value) => value?.replace(/^Bearer /i, "")).filter((value): value is string => typeof value === "string" && value.length >= 8),
    ...hiddenAddressParts(config.baseUrl).filter((part) => part.length >= 4),
  ].sort((a, b) => b.length - a.length);
}

/** `text` with each known value replaced by "[redacted]". */
function redactKnown(text: string, known: readonly string[]): string {
  return known.reduce((result, value) => result.split(value).join("[redacted]"), text);
}

/** Control characters (line breaks, escapes) as single spaces: an embedder's text kept to one log line. */
function oneLine(text: string): string {
  return text.replace(/[\u0000-\u001f\u007f-\u009f]+/g, " ");
}

/** Whether an address has a user name or password in it (one that isn't a URL has none to tell). */
function hasCredentials(url: string): boolean {
  try {
    const parsed = new URL(url);
    return Boolean(parsed.username || parsed.password);
  } catch {
    return false;
  }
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
// A URL inside the embedder's answer. The lookbehind stops a match restarting inside a run of word
// characters, so the scan stays linear.
const URL_IN_TEXT = /(?<![\w.+-])[a-z][a-z0-9+.-]*:\/\/[^\s'"<>]+/gi;
/** Every URL in a text shown as displayEmbeddingUrl shows it. */
function maskUrlsInText(text: string): string {
  return text.replace(URL_IN_TEXT, (found) => displayEmbeddingUrl(found));
}
/** The start of the embedder's own errors about a reply it couldn't use (embedTexts, validateEmbedding). */
const OWN_REPLY_ERROR = /^embedding response /;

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
 * Why an embed request failed, for a person (#411), built only from our own parts, never from fetch's or the
 * network's message text: the address (as displayEmbeddingUrl shows it), and
 * - for no answer in time, the seconds;
 * - for an HTTP error, its status and the embedder's own answer (the server's text, trimmed);
 * - for a reply that came but couldn't be used, our own reason;
 * - for a connection that failed, the error code mapped to words (refused, DNS, TLS, closed), the code kept;
 *   an unknown one as its code, or "unknown error".
 */
export function describeEmbedFailure(error: unknown, url: string, timeoutMs: number, options: { credentialsInAddress?: boolean; redactAnswer?: (text: string) => string } = {}): string {
  const failure = (error ?? {}) as { name?: unknown; status?: unknown; cause?: unknown; unavailable?: unknown; message?: unknown };
  if (failure.name === "AbortError" || failure.name === "TimeoutError") {
    return `no answer from ${url} within ${Math.round(timeoutMs / 1000)} s (a model that is still loading can take longer)`;
  }
  const message = typeof failure.message === "string" ? failure.message : "";
  if (typeof failure.status === "number") {
    // The message is the embedder's answer (its JSON error text), or ours when it gave none.
    // Redacted first (a URL mask stops at a quote or a space, and a cut could split a value), then its URLs
    // masked, kept to one line, and cut.
    const answer = message === `embedding request failed with HTTP ${failure.status}` ? "" : oneLine(maskUrlsInText((options.redactAnswer ?? String)(message))).trim().slice(0, 200);
    return answer ? `${url} answered HTTP ${failure.status} (${answer})` : `${url} answered HTTP ${failure.status}`;
  }
  // embedTexts marks a request that never got an answer; anything else came after one.
  if (failure.unavailable !== true) {
    const reason = OWN_REPLY_ERROR.test(message) ? message : failure.name === "SyntaxError" ? "the reply isn't JSON" : "unknown error";
    return `${url} answered, but the reply couldn't be used (${reason})`;
  }
  if (options.credentialsInAddress) return `couldn't reach ${url} (the address has a user name or password in it, which isn't sent)`;
  const cause = failure.cause as { message?: unknown } | undefined;
  // Read, never shown: undici's words for a redirect it refused.
  if (cause?.message === "unexpected redirect") return `${url} answered with a redirect, which isn't followed for this endpoint`;
  const code = failureCode(cause);
  const reason = code && NETWORK_FAILURES[code]
    ? NETWORK_FAILURES[code]
    : code && TLS_FAILURE_CODE.test(code)
      ? "the TLS handshake failed: http and https mixed up, or a certificate problem"
      : code === "ERR_INVALID_URL"
        ? "the address isn't a valid URL"
        : undefined;
  return `couldn't reach ${url} (${reason ? `${reason}; ${code}` : code ?? "unknown error"})`;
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
  // OPENAI_BASE_URL set to another address: nothing is sent. Returned before the cut below, so the fix is never shortened.
  if (resolved.unavailable === OPENAI_BASE_URL_NOT_READ) {
    return { providerId: resolved.id, model: resolved.model, baseUrl: resolved.baseUrl, error: resolved.unavailable };
  }
  // The request embedTexts makes for this config.
  const requested = `${trimTrailingSlash(resolved.baseUrl)}/embeddings`;
  // Memory's OpenAI and OpenAI-compatible embedders with no key (#753): the Test and the doctor say which variables
  // the embedder reads its key from, and where to set EMBEDDER_API_KEY. Names only, never a value.
  const keyless = !resolved.apiKey && (resolved.id === "openai" || resolved.id === "openai-compatible");
  const noKey = resolved.id === "openai"
    ? `memory's OpenAI embedder reads its key from EMBEDDER_API_KEY, then OPENAI_API_KEY, and neither has a value in the environment this check ran in (the gateway's, or \`mindstone doctor\`'s). If you set OPENAI_API_KEY for the gateway, it didn't reach the embedder. The gateway removes hosted provider keys when it starts, unless MSA_ALLOW_HOST_PROVIDER_ENV=1. Set EMBEDDER_API_KEY: ${NO_KEY_FIX}`
    : `memory's OpenAI-compatible embedder reads its key only from EMBEDDER_API_KEY, which has no value in the environment this check ran in (the gateway's, or \`mindstone doctor\`'s), and never reads OPENAI_API_KEY. If this endpoint needs a key, set EMBEDDER_API_KEY: ${NO_KEY_FIX}`;
  // A keyless request that was sent went to an address that isn't OpenAI's own (that one is refused below): there,
  // openai: reads only EMBEDDER_API_KEY.
  const noKeyElsewhere = resolved.id === "openai"
    ? `memory's OpenAI embedder reads its key only from EMBEDDER_API_KEY at an address other than OpenAI's own, and reads OPENAI_API_KEY only for OpenAI's own address. EMBEDDER_API_KEY has no value in the environment this check ran in (the gateway's, or \`mindstone doctor\`'s). If this endpoint needs a key, set EMBEDDER_API_KEY: ${NO_KEY_FIX}`
    : noKey;
  const openAiOwn = isOpenAiOwnEmbeddingsUrl(requested);
  // A keyless request there is refused without being sent. Returned before the cut below, so it is never shortened.
  if (keyless && openAiOwn) {
    return {
      providerId: resolved.id,
      model: resolved.model,
      baseUrl: resolved.baseUrl,
      error: `nothing was sent to ${displayEmbeddingUrl(requested)} (OpenAI's own address) because there is no key: ${noKey}`,
    };
  }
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
    // The embedder's own answer (an HTTP error's text) is the one outside text shown: the key and header values,
    // and the parts of the address that aren't shown, are redacted from it in case it repeats them.
    // Only that answer is redacted, before anything else is done to it: our own words and the address as
    // shown carry none of these values.
    const known = knownRequestSecrets(resolved);
    const redactAnswer = (text: string) => redactKnown(text, known);
    // An upstream error is cut short (#140 review).
    const cut = (text: string) => (text.length > 300 ? `${text.slice(0, 300)}…` : text);
    const credentialsInAddress = hasCredentials(requested);
    // The address and the cause (#411), from our own parts; an enterprise endpoint that isn't registered says
    // why in our own words.
    const message = resolved.unavailable ?? describeEmbedFailure(error, displayEmbeddingUrl(requested), timeoutMs, { credentialsInAddress, redactAnswer });
    const status = (error as { status?: unknown } | undefined)?.status;
    const described = cut(message);
    // A keyless request answered 401 or 403 (#753): which variables the key is read from, after the cut, so it is
    // never shortened. A cut text already ends in its ellipsis.
    // An address shown as OpenAI's own that isn't says why it is another address.
    const shownNote = resolved.id === "openai" ? openAiAddressNote(displayEmbeddingUrl(requested)) : "";
    const noKeySent = keyless && (status === 401 || status === 403) ? `${described.endsWith("…") ? " " : ". "}No key was sent${shownNote}: ${noKeyElsewhere}` : "";
    return {
      providerId: resolved.id,
      model: resolved.model,
      baseUrl: resolved.baseUrl,
      error: `${described}${noKeySent}`,
      ...(typeof status === "number" ? { httpStatus: status, httpMessage: cut(oneLine(maskUrlsInText(redactAnswer(error instanceof Error ? error.message : "")))) } : {}),
    };
  }
}

/**
 * Why an enterprise endpoint's key, headers or stored env values aren't sent for embedding, or undefined: one is a
 * copy of a stored secret the endpoint doesn't own, or a stored secret it owns can't be read (the stored secret ownership
 * rule, the same check the gateway makes before a chat call). Names secrets, never values.
 */
export function enterpriseEmbeddingOwnerRefusal(agentDir: string, dataDir: string, providerId: string): string | undefined {
  const found = findCrossOwnerSecretCopies([agentDir], dataDir, { providerId });
  const user = { kind: "provider" as const, id: providerId };
  const copy = found.entries[0];
  if (copy) return crossOwnerCopyMessage(printableKeySourceText(refusedKeySourceDescription(copy)), user, copy.copy);
  const unchecked = found.unchecked[0];
  if (unchecked) return crossOwnerCopyMessage(printableKeySourceText(refusedKeySourceDescription(unchecked)), user, { error: unchecked.error });
  return undefined;
}

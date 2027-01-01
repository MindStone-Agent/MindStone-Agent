/**
 * Which model may sit in the decision slot, and whether it answers (#317 phase 2, decision models).
 *
 * Wire-compatible with the Arbiter engine's /v1/systemone protocol as of arbiter commit 2df5e65; independent implementation.
 * MindStone-Agent ships its own Definition runner.
 *
 * - The decision model is named `provider/model` in `routing.backgroundDecisionModel`, and the provider must
 *   be an Ollama entry in Pi's models.json (its id or name says Ollama; the setup's Ollama preset registers as
 *   `ollama`, "Ollama (local)"). Its baseUrl is where /v1/systemone is asked.
 * - Refused in every mode: a name matching /cloud/i, a provider served from ollama.com, a model Ollama marks as
 *   remote (`remote_host` or `remote_model` in /api/show or /api/tags), and a chat model (its /api/show
 *   capabilities list "completion" and not "decision"). A model the probe can't get an answer from is not a
 *   decision model either.
 * - Residual risk: when both /api/show and /api/tags fail to answer, only the probe decides, so a remote or
 *   chat model whose server still answers /v1/systemone would pass. Both are asked first for that reason.
 * - The probe: one yes/no question on /v1/systemone with a 120 s timeout (a cold load can take about 34 s).
 *   A decision model has no chat, so /api/chat is never a health check.
 */
import { ollamaBaseUrl, readIsolatedModelsConfig, type IsolatedModelsConfig, type IsolatedProviderConfig } from "../provider/local-models.js";
import { runtimePathsFromEnv } from "../paths/runtime.js";
import { DecisionError, ollamaServerRoot, postSystemOne, type SystemOneAttempt } from "./client.js";

export const DECISION_PROBE_TIMEOUT_MS = 120_000;
/** The suggested decision model (about 4.6 GB), and the larger one (about 9.5 GB). */
export const DECISION_MODEL_SUGGESTED = "tev1:latest";
export const DECISION_MODEL_LARGER = "nimble:latest";
export const DECISION_PROBE_BODY_STATE = { probe: true } as const;

/** The fix doctor and the events name for any refused decision model. */
export const DECISION_MODEL_FIX = `set routing.backgroundDecisionModel to a decision model on a local Ollama provider, for example ollama/${DECISION_MODEL_SUGGESTED} (on the Ollama host: ollama pull ${DECISION_MODEL_SUGGESTED}), or clear it to leave learning and the working note's background updates off`;

export type DecisionModelTarget = { name: string; providerId: string; model: string; baseUrl: string };
export type DecisionModelResolution = ({ ok: true } & DecisionModelTarget) | { ok: false; reason: string; fix: string };

/** A cloud tag, in the model's name or its provider's. */
export function isCloudDecisionModelName(name: string): boolean {
  return /cloud/i.test(name);
}

export function isOllamaProviderEntry(providerId: string, entry: IsolatedProviderConfig | undefined): boolean {
  if (!entry) return false;
  return /ollama/i.test(providerId) || (typeof entry.name === "string" && /ollama/i.test(entry.name));
}

function hostOf(baseUrl: string): string | undefined {
  try {
    const url = new URL(baseUrl);
    return url.protocol === "http:" || url.protocol === "https:" ? url.hostname.toLowerCase() : undefined;
  } catch {
    return undefined;
  }
}

/**
 * The decision model a setting names, checked without a network call: a provider/model name, no cloud tag,
 * an Ollama provider entry with an http(s) base URL that isn't ollama.com.
 */
export function resolveDecisionModel(name: string, models: IsolatedModelsConfig): DecisionModelResolution {
  const refuse = (reason: string) => ({ ok: false as const, reason, fix: DECISION_MODEL_FIX });
  const slash = name.indexOf("/");
  if (slash <= 0 || slash === name.length - 1) return refuse(`${name} isn't named as provider/model`);
  if (isCloudDecisionModelName(name)) return refuse(`${name} is a cloud model; decision models run locally only`);
  const providerId = name.slice(0, slash);
  const model = name.slice(slash + 1);
  const entry = models.providers?.[providerId];
  if (!entry) return refuse(`the provider ${providerId} isn't set up (models.json has no such provider)`);
  if (!isOllamaProviderEntry(providerId, entry)) return refuse(`the provider ${providerId} isn't an Ollama provider; a decision model is asked on Ollama's /v1/systemone`);
  const baseUrl = typeof entry.baseUrl === "string" ? entry.baseUrl.trim() : "";
  const host = hostOf(baseUrl);
  if (!host) return refuse(`the provider ${providerId} has no http(s) base URL`);
  if (host === "ollama.com" || host.endsWith(".ollama.com")) return refuse(`the provider ${providerId} is served from ollama.com; decision models run locally only`);
  return { ok: true, name, providerId, model, baseUrl: ollamaServerRoot(baseUrl) };
}

export type DecisionProbe =
  | { ok: true; latencyMs: number; capabilities?: string[] }
  | { ok: false; refused: boolean; error: string; fix?: string; latencyMs?: number };

type ProbeOptions = { baseUrl: string; model: string; timeoutMs?: number; fetchImpl?: typeof fetch; now?: () => number; onAttempt?: (attempt: SystemOneAttempt) => void };

const SHOW_MAX_BYTES = 2 * 1024 * 1024;

async function getJson(fetchImpl: typeof fetch, url: string, init: RequestInit, signal: AbortSignal): Promise<{ status: number; body: unknown }> {
  const response = await fetchImpl(url, { ...init, redirect: "error", signal });
  const reader = response.body?.getReader();
  const chunks: Uint8Array[] = [];
  let size = 0;
  if (reader) {
    for (;;) {
      const { done, value } = await reader.read();
      if (done) break;
      size += value.byteLength;
      if (size > SHOW_MAX_BYTES) {
        await reader.cancel().catch(() => undefined);
        return { status: response.status, body: undefined };
      }
      chunks.push(value);
    }
  }
  let body: unknown;
  try {
    body = JSON.parse(Buffer.concat(chunks).toString("utf-8"));
  } catch {
    body = undefined;
  }
  return { status: response.status, body };
}

/** An Ollama tag as Ollama resolves it: a name without a tag means `:latest` (tev1 is tev1:latest). */
export function normalizeOllamaTag(tag: string): string {
  const trimmed = tag.trim().toLowerCase();
  const slash = trimmed.lastIndexOf("/");
  return trimmed.indexOf(":", slash + 1) >= 0 ? trimmed : `${trimmed}:latest`;
}

/** Whether Ollama marks a model description (from /api/show or an /api/tags entry) as served remotely. */
export function ollamaMarksRemote(entry: unknown): boolean {
  if (!entry || typeof entry !== "object") return false;
  const record = entry as Record<string, unknown>;
  const filled = (value: unknown) => typeof value === "string" && value.trim() !== "";
  return filled(record.remote_host) || filled(record.remote_model) || record.remote === true;
}

/**
 * Whether a model can sit in the decision slot and answers there: /api/show (remote? a chat model?), the
 * /api/tags entry (remote?), then the /v1/systemone probe. `refused` marks a model that will never answer as a
 * decision model as configured (cloud or remote, a chat model, a server without /v1/systemone, a model the
 * server rejects); a model that is missing or a server that is down is not refused, only not answering.
 */
export async function probeDecisionModel(options: ProbeOptions): Promise<DecisionProbe> {
  const fetchImpl = options.fetchImpl ?? fetch;
  const now = options.now ?? Date.now;
  const timeoutMs = options.timeoutMs ?? DECISION_PROBE_TIMEOUT_MS;
  const started = now();
  const deadline = started + timeoutMs;
  const root = ollamaServerRoot(options.baseUrl);
  const refused = (error: string, fix = DECISION_MODEL_FIX): DecisionProbe => ({ ok: false, refused: true, error, fix });
  if (isCloudDecisionModelName(options.model)) return refused(`${options.model} is a cloud model; decision models run locally only`);
  let capabilities: string[] | undefined;
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), Math.min(timeoutMs, 15_000));
  try {
    try {
      const show = await getJson(fetchImpl, `${root}/api/show`, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ model: options.model }) }, controller.signal);
      if (show.status === 200 && show.body && typeof show.body === "object") {
        if (ollamaMarksRemote(show.body)) return refused(`Ollama serves ${options.model} remotely; decision models run locally only`);
        const list = (show.body as { capabilities?: unknown }).capabilities;
        if (Array.isArray(list)) {
          capabilities = list.filter((value): value is string => typeof value === "string");
          if ((capabilities.includes("completion") || capabilities.includes("chat")) && !capabilities.includes("decision")) {
            return refused(`${options.model} is a chat model, not a decision model (Ollama lists ${capabilities.join(", ") || "no capabilities"})`);
          }
        }
      }
    } catch {
      // No description: the probe below decides.
    }
    try {
      const tags = await getJson(fetchImpl, `${root}/api/tags`, { method: "GET" }, controller.signal);
      const listed = tags.status === 200 && Array.isArray((tags.body as { models?: unknown } | undefined)?.models) ? (tags.body as { models: unknown[] }).models : [];
      const wanted = normalizeOllamaTag(options.model);
      const entry = listed.find((m) => m && typeof m === "object" && [(m as { name?: unknown }).name, (m as { model?: unknown }).model].some((tag) => typeof tag === "string" && normalizeOllamaTag(tag) === wanted));
      if (entry && ollamaMarksRemote(entry)) return refused(`Ollama serves ${options.model} remotely; decision models run locally only`);
    } catch {
      // No listing: the probe below decides.
    }
  } finally {
    clearTimeout(timer);
  }
  try {
    await postSystemOne({
      baseUrl: root,
      body: { model: options.model, state: { ...DECISION_PROBE_BODY_STATE }, questions: { up: { type: "noul", instructions: "Is probe true?", criteria: { true: "yes", false: "no" } } } },
      deadline,
      fetchImpl,
      now,
      ...(options.onAttempt ? { onAttempt: options.onAttempt } : {}),
    });
    return { ok: true, latencyMs: now() - started, ...(capabilities ? { capabilities } : {}) };
  } catch (error) {
    const latencyMs = now() - started;
    if (!(error instanceof DecisionError)) return { ok: false, refused: false, error: "the probe failed", latencyMs };
    switch (error.kind) {
      case "no_systemone":
        return { ...refused(error.message, "upgrade the Ollama host to 0.35.0 or later, then pull a decision model"), latencyMs } as DecisionProbe;
      case "rejected":
        return { ...refused(`${options.model} is not a decision model: ${error.message}`), latencyMs } as DecisionProbe;
      case "model_not_found":
        return { ok: false, refused: false, error: `${options.model} is not on that Ollama server`, fix: `on the Ollama host: ollama pull ${options.model}`, latencyMs };
      default:
        return { ok: false, refused: false, error: error.message, latencyMs };
    }
  }
}

/** The model tags an Ollama server lists (/api/tags), or [] when it can't be asked. */
export async function ollamaTagNames(options: { baseUrl: string; timeoutMs?: number; fetchImpl?: typeof fetch }): Promise<string[]> {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), options.timeoutMs ?? 3_000);
  try {
    const tags = await getJson(options.fetchImpl ?? fetch, `${ollamaServerRoot(options.baseUrl)}/api/tags`, { method: "GET" }, controller.signal);
    const models = tags.status === 200 ? (tags.body as { models?: unknown } | undefined)?.models : undefined;
    if (!Array.isArray(models)) return [];
    return models
      .filter((m) => m && typeof m === "object" && !ollamaMarksRemote(m))
      .map((m) => (m as { name?: unknown }).name)
      .filter((name): name is string => typeof name === "string" && name.length > 0 && name.length <= 200);
  } catch {
    return [];
  }
  finally {
    clearTimeout(timer);
  }
}

/** A model's digest as its Ollama server lists it, or why it can't be read. */
export type OllamaDigestReading = { ok: true; digest: string; remote: boolean } | { ok: false; reason: string };

/** A digest as /api/tags may give it: 12 or more hex digits after an optional `sha256:` prefix. */
const LISTED_DIGEST = /^(?:sha256:)?([0-9a-f]{12,})$/i;

/**
 * A model's digest as its Ollama server lists it: `GET /api/tags` at the decisions' own server root (ollamaServerRoot;
 * `/api/show` carries no digest), the one reader every caller shares. The rules: a 2xx answer only; no redirect
 * followed (getJson), so the digest comes from the server named or not at all; the entry matched by its name or model,
 * exactly or by Ollama's tag rule (a name without a tag is `:latest`); and hex only, 12 or more digits after an
 * optional `sha256:` prefix, returned lowercase without the prefix. `remote` says Ollama marks the entry as served
 * remotely; the reader doesn't refuse one, its caller decides. Not ok, with the reason, otherwise.
 */
export async function ollamaModelDigest(options: { baseUrl: string; model: string; timeoutMs?: number; fetchImpl?: typeof fetch }): Promise<OllamaDigestReading> {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), options.timeoutMs ?? 3_000);
  try {
    const tags = await getJson(options.fetchImpl ?? fetch, `${ollamaServerRoot(options.baseUrl)}/api/tags`, { method: "GET" }, controller.signal);
    if (tags.status < 200 || tags.status > 299) return { ok: false, reason: `/api/tags answered HTTP ${tags.status}` };
    const models = (tags.body as { models?: unknown } | undefined)?.models;
    if (!Array.isArray(models)) return { ok: false, reason: "/api/tags gave no model list" };
    const tagsOf = (m: unknown) => [(m as { name?: unknown }).name, (m as { model?: unknown }).model].filter((tag): tag is string => typeof tag === "string");
    const listed = models.filter((m) => m && typeof m === "object");
    const wanted = normalizeOllamaTag(options.model);
    const entry = listed.find((m) => tagsOf(m).includes(options.model)) ?? listed.find((m) => tagsOf(m).some((tag) => normalizeOllamaTag(tag) === wanted));
    if (!entry) return { ok: false, reason: `/api/tags does not list ${options.model}` };
    const digest = (entry as { digest?: unknown }).digest;
    const hex = typeof digest === "string" ? LISTED_DIGEST.exec(digest.trim())?.[1] : undefined;
    if (!hex) return { ok: false, reason: `/api/tags gives no hex digest for ${options.model}` };
    return { ok: true, digest: hex.toLowerCase(), remote: ollamaMarksRemote(entry) };
  } catch (error) {
    return { ok: false, reason: `/api/tags could not be read (${error instanceof Error ? error.message : String(error)})` };
  } finally {
    clearTimeout(timer);
  }
}

/** The Ollama server's version as it gives it, or why it can't be read; with the server root it was read from. */
export type OllamaVersionReading = { ok: true; version: string; serverRoot: string } | { ok: false; reason: string; serverRoot: string };

/** The longest version string read: anything longer reads as no version. */
const OLLAMA_VERSION_MAX_CHARS = 64;

/**
 * The Ollama server's version, for a recorded run to name (#317): `GET /api/version` at the decisions' own server root
 * (ollamaServerRoot), by the same rules as ollamaModelDigest (getJson): a 2xx answer only, no redirect followed, the body
 * bounded, and the version read as data, a non-empty string of at most OLLAMA_VERSION_MAX_CHARS printable characters.
 * Not ok, with the reason, otherwise. The server root it read from is returned either way, so a caller names it without
 * building a server URL of its own.
 */
export async function ollamaServerVersion(options: { baseUrl: string; timeoutMs?: number; fetchImpl?: typeof fetch }): Promise<OllamaVersionReading> {
  const serverRoot = ollamaServerRoot(options.baseUrl);
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), options.timeoutMs ?? 3_000);
  try {
    const answer = await getJson(options.fetchImpl ?? fetch, `${serverRoot}/api/version`, { method: "GET" }, controller.signal);
    if (answer.status < 200 || answer.status > 299) return { ok: false, reason: `/api/version answered HTTP ${answer.status}`, serverRoot };
    const version = (answer.body as { version?: unknown } | undefined)?.version;
    if (typeof version !== "string" || version.length === 0 || version.length > OLLAMA_VERSION_MAX_CHARS || !/^[\x21-\x7e]+$/.test(version)) return { ok: false, reason: "/api/version gave no version", serverRoot };
    return { ok: true, version, serverRoot };
  } catch (error) {
    return { ok: false, reason: `/api/version could not be read (${error instanceof Error ? error.message : String(error)})`, serverRoot };
  } finally {
    clearTimeout(timer);
  }
}

/** The tev1 tag a listing holds (tev1:latest first), or undefined. Never a cloud tag. */
export function suggestedDecisionTag(tags: readonly string[]): string | undefined {
  const tev1 = tags.filter((tag) => /^tev1(?::|$)/i.test(tag) && !isCloudDecisionModelName(tag));
  return tev1.find((tag) => tag === DECISION_MODEL_SUGGESTED) ?? tev1[0];
}

/** The first local Ollama provider entry in models.json, for a suggestion when no decision model is set. */
export function firstOllamaProvider(models: IsolatedModelsConfig): { providerId: string; baseUrl: string } | undefined {
  for (const [providerId, entry] of Object.entries(models.providers ?? {})) {
    if (!isOllamaProviderEntry(providerId, entry) || isCloudDecisionModelName(providerId)) continue;
    const baseUrl = typeof entry.baseUrl === "string" ? entry.baseUrl.trim() : "";
    const host = hostOf(baseUrl);
    if (!host || host === "ollama.com" || host.endsWith(".ollama.com")) continue;
    return { providerId, baseUrl };
  }
  return undefined;
}

/**
 * What setup needs for the decision-model default (#317 phase 2): the tags the local Ollama lists (/api/tags) at
 * the first Ollama provider in Pi's models.json, else OLLAMA_BASE_URL, and that provider's id. A short timeout;
 * no tags when it can't ask. For `mindstone onboard`, `mindstone config` and the Pi adapter's config command.
 */
export async function ollamaDecisionSetupOptions(agentDir: string = runtimePathsFromEnv().piAgentDir, fetchImpl?: typeof fetch): Promise<{ ollamaTags: string[]; ollamaProviderId?: string }> {
  try {
    const ollama = firstOllamaProvider(readIsolatedModelsConfig(agentDir).config);
    const ollamaTags = await ollamaTagNames({ baseUrl: ollama?.baseUrl ?? ollamaBaseUrl(), timeoutMs: 3_000, ...(fetchImpl ? { fetchImpl } : {}) });
    return { ollamaTags, ...(ollama ? { ollamaProviderId: ollama.providerId } : {}) };
  } catch {
    return { ollamaTags: [] };
  }
}

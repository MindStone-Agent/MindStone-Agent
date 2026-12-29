/**
 * Usage attribution (#323): who and what each model call is for, carried with the call's async
 * context, and the one place every model-call path reports a call's token counts.
 *
 * - A turn (the gateway's runConfiguredRoute), a request handler or a background job sets the
 *   attribution once (`withUsageAttribution`); every model call under it, however deep (a tool
 *   round, a delegated child, a recall embedding), reads it from the async context.
 * - A call site that knows what a call is for names it (`withUsagePurpose`): a title, a summary, a
 *   recall embedding, the vision describer.
 * - `recordModelUsage` joins the call's counts with the attribution and hands one row to the sink
 *   the gateway registered (the usage ledger). No sink (the CLI, a unit), nothing is kept.
 *
 * A row holds counts and metadata only: never a prompt, a reply, a tool's arguments or result, or a
 * provider's error text (which can quote the request). Recording never fails or slows the call it
 * follows: a sink that throws is logged once and ignored.
 */
import { AsyncLocalStorage } from "node:async_hooks";

/** What a model call was for. */
export const USAGE_PURPOSES = [
  "chat_reply",
  "tool_round",
  "delegate_child",
  "title",
  "summary",
  "compaction",
  "memory_embed",
  "memory_recall",
  "kb_embed",
  "kb_recall",
  "embed_probe",
  "memory_decision",
  "memory_writer",
  "working_note_decision",
  "working_note_writer",
  "recall_relevance",
  "experiential_weighting",
  "vision_describe",
  "provider_test",
  "skill_builder",
  "proposal_repair",
] as const;
export type UsagePurpose = (typeof USAGE_PURPOSES)[number];

export function isUsagePurpose(value: unknown): value is UsagePurpose {
  return typeof value === "string" && (USAGE_PURPOSES as readonly string[]).includes(value);
}

/** "agent_owner": a User agent's own owner (#391). */
export type UsageAudience = "owner" | "non_owner" | "tenant" | "system" | "agent_owner";

/** Who and what a call is for. Every field is an id or a label, never message text. */
export type UsageAttribution = {
  /** The Console user id, or `<channel>:<sender>` for a connector, or "system" for background work. */
  userId?: string;
  audience?: UsageAudience;
  agentId?: string;
  personaId?: string;
  /** The Console conversation id, else the session key. */
  conversationId?: string;
  sessionKey?: string;
  /** The turn's run id (runManager). */
  runId?: string;
  /** A delegated child's parent run: its calls are `delegate_child` rows linked to that run. */
  parentRunId?: string;
  /** Set by withUsagePurpose: what the next calls are for, ahead of any inferred purpose. */
  purpose?: UsagePurpose;
};

const storage = new AsyncLocalStorage<UsageAttribution>();

/**
 * Runs `fn` with `attribution` merged over the current one (or, with `replace`, instead of it: a
 * background job that must not inherit the turn that happened to start it). The object given is
 * the store itself, so `updateUsageAttribution` inside `fn` can fill in what is learned later (the
 * run id, the answering persona) without reaching the caller's context.
 */
export function withUsageAttribution<T>(attribution: UsageAttribution, fn: () => T, options: { replace?: boolean } = {}): T {
  const base = options.replace ? {} : storage.getStore() ?? {};
  const store: UsageAttribution = { ...base, ...definedOnly(attribution) };
  return storage.run(store, fn);
}

/** Runs `fn` with calls under it counted as `purpose`. */
export function withUsagePurpose<T>(purpose: UsagePurpose, fn: () => T): T {
  return withUsageAttribution({ purpose }, fn);
}

/** The attribution in effect here (a copy). */
export function currentUsageAttribution(): UsageAttribution {
  return { ...(storage.getStore() ?? {}) };
}

/** Fills in fields of the attribution in effect (the store withUsageAttribution made for this scope). */
export function updateUsageAttribution(patch: UsageAttribution): void {
  const store = storage.getStore();
  if (store) Object.assign(store, definedOnly(patch));
}

function definedOnly(value: UsageAttribution): UsageAttribution {
  return Object.fromEntries(Object.entries(value).filter(([, v]) => v !== undefined && v !== null && v !== "")) as UsageAttribution;
}

/** One model call's counts, as a call site reports them. */
export type ModelUsageReport = {
  provider: string;
  model: string;
  /** The deployment the call went to, when the provider names one (an Azure Foundry deployment). */
  deployment?: string;
  /** Input tokens not read from a cache. */
  inputTokens?: number;
  outputTokens?: number;
  /** Input tokens read from the provider's prompt cache. */
  cachedTokens?: number;
  /** Input tokens written to the provider's prompt cache. */
  cacheWriteTokens?: number;
  /** Reasoning tokens (a part of outputTokens, as providers count them). */
  reasoningTokens?: number;
  /** The counts are the gateway's estimate, not the provider's. */
  estimated?: boolean;
  /** What the call was for when the call site knows it better than the context (a session's tool round). */
  purpose?: UsagePurpose;
  /** Names of the tools the model called in this round. Names only, never arguments. */
  toolNames?: string[];
  /** How the call ended (stop, toolUse, length, error, aborted). Never the error's text. */
  stopReason?: string;
  durationMs?: number;
};

/** A row as the ledger stores it. */
export type ModelUsageRow = UsageAttribution & Required<Pick<ModelUsageReport, "provider" | "model">> & {
  at: string;
  purpose: UsagePurpose;
  deployment?: string;
  inputTokens: number;
  outputTokens: number;
  cachedTokens: number;
  cacheWriteTokens: number;
  reasoningTokens: number;
  estimated: boolean;
  toolNames: string[];
  stopReason?: string;
  durationMs?: number;
};

export type ModelUsageSink = (row: ModelUsageRow) => void;

let sink: ModelUsageSink | undefined;
let sinkFailureLogged = false;

/** Registers (or, with undefined, removes) where usage rows go. The gateway registers its ledger. */
export function setModelUsageSink(next: ModelUsageSink | undefined): void {
  sink = next;
  sinkFailureLogged = false;
}

const count = (value: unknown): number => (typeof value === "number" && Number.isFinite(value) && value > 0 ? Math.round(value) : 0);
/** A provider, model or stop reason: one token of printable characters (model ids carry ":", "[1m]" and the like), never a sentence. */
const SHORT_LABEL = /^[^\s\u0000-\u001f\u007f"'`<>\\]{1,200}$/;
const label = (value: unknown): string | undefined => (typeof value === "string" && SHORT_LABEL.test(value.trim()) ? value.trim() : undefined);
/** Tool names as Pi registers them (letters, digits, _ . - :), at most 32 a round. */
const TOOL_NAME = /^[A-Za-z0-9_.:-]{1,64}$/;

/**
 * Reports one model call. `fallbackPurpose` is used when neither the report nor the context names
 * one. Never throws.
 */
export function recordModelUsage(report: ModelUsageReport, fallbackPurpose: UsagePurpose): void {
  if (!sink) return;
  try {
    const context = storage.getStore() ?? {};
    // A delegated child's replies and tool rounds are delegate_child rows, linked to the parent run.
    const inferred = report.purpose ?? fallbackPurpose;
    const purpose: UsagePurpose = context.purpose
      ?? (context.parentRunId && (inferred === "chat_reply" || inferred === "tool_round") ? "delegate_child" : inferred);
    const row: ModelUsageRow = {
      ...definedOnly(context),
      at: new Date().toISOString(),
      provider: label(report.provider) ?? "unknown",
      model: label(report.model) ?? "unknown",
      ...(label(report.deployment) ? { deployment: label(report.deployment) } : {}),
      purpose,
      inputTokens: count(report.inputTokens),
      outputTokens: count(report.outputTokens),
      cachedTokens: count(report.cachedTokens),
      cacheWriteTokens: count(report.cacheWriteTokens),
      reasoningTokens: count(report.reasoningTokens),
      estimated: report.estimated === true,
      toolNames: [...new Set((report.toolNames ?? []).filter((name) => typeof name === "string" && TOOL_NAME.test(name)))].slice(0, 32),
      ...(label(report.stopReason) ? { stopReason: label(report.stopReason) } : {}),
      ...(typeof report.durationMs === "number" && Number.isFinite(report.durationMs) ? { durationMs: Math.max(0, Math.round(report.durationMs)) } : {}),
    };
    sink(row);
  } catch (error) {
    if (!sinkFailureLogged) {
      sinkFailureLogged = true;
      console.warn(`[mindstone] a model call's usage could not be recorded: ${error instanceof Error ? error.name : "error"}`);
    }
  }
}

/** A rough token count for text the provider gave no count for (about 4 characters a token). */
export function estimateUsageTokens(...texts: Array<string | undefined>): number {
  const chars = texts.reduce((total, text) => total + (text?.length ?? 0), 0);
  return chars > 0 ? Math.ceil(chars / 4) : 0;
}

/**
 * Counts from a Pi assistant message's `usage` (input excludes cache reads and writes; reasoning is
 * part of output). Undefined when the message carries none, or only zeros (a provider that sent no
 * usage): the caller estimates then.
 */
export function usageFromPiMessage(message: unknown): Pick<ModelUsageReport, "inputTokens" | "outputTokens" | "cachedTokens" | "cacheWriteTokens" | "reasoningTokens"> | undefined {
  const usage = message && typeof message === "object" ? (message as { usage?: unknown }).usage : undefined;
  if (!usage || typeof usage !== "object") return undefined;
  const record = usage as Record<string, unknown>;
  const counts = {
    inputTokens: count(record.input),
    outputTokens: count(record.output),
    cachedTokens: count(record.cacheRead),
    cacheWriteTokens: count(record.cacheWrite),
    reasoningTokens: count(record.reasoning),
  };
  return counts.inputTokens + counts.outputTokens + counts.cachedTokens + counts.cacheWriteTokens > 0 ? counts : undefined;
}

/** The deployment a Pi model is: an Azure model's id is its deployment name. */
export function piModelDeployment(model: { api?: unknown; id?: unknown }): string | undefined {
  return typeof model.api === "string" && model.api.startsWith("azure-") && typeof model.id === "string" ? model.id : undefined;
}

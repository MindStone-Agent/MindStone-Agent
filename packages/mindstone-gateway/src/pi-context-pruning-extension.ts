import {
  resolveContextManagementPolicy,
  type ContextManagementPolicy,
  type MindStonePiCompactionConfig,
  type ResolvedSlidingWindowContextPolicy,
} from "@mindstone-agent/core";
import { withoutEarlierUserImages } from "./turn-images.js";

export type MindStonePiExtensionApi = {
  on(event: "context", handler: MindStonePiContextHandler): void;
  on(event: "session_before_compact", handler: MindStonePiSessionBeforeCompactHandler): void;
  /** Pi's tools: every configured one with its schema, and the names active this turn (what the model is sent). */
  getAllTools?(): Array<{ name: string; description?: string; parameters?: unknown }>;
  getActiveTools?(): string[];
};

export type MindStonePiExtensionFactory = (api: MindStonePiExtensionApi) => void;

export type MindStonePiContextMessage = {
  role?: string;
  content?: unknown;
  [key: string]: unknown;
};

export type MindStonePiContextEvent = {
  type: "context";
  messages: MindStonePiContextMessage[];
};

export type MindStonePiContext = {
  model?: {
    contextWindow?: number;
    maxTokens?: number;
    provider?: string;
    id?: string;
  };
  /** The system prompt the model is sent (Pi's context event leaves it out of `messages`). */
  getSystemPrompt?(): string;
  sessionManager?: { getSessionId?(): string };
};

export type MindStonePiContextResult = {
  messages: MindStonePiContextMessage[];
};

export type MindStonePiContextHandler = (
  event: MindStonePiContextEvent,
  ctx: MindStonePiContext,
) => MindStonePiContextResult | undefined | Promise<MindStonePiContextResult | undefined>;

export type MindStonePiExtensionFactoryOptions = {
  contextManagement?: ContextManagementPolicy;
  compaction?: MindStonePiCompactionConfig;
  noExtensions?: boolean;
};

export type MindStonePiFileOperations = {
  read?: Iterable<string>;
  edited?: Iterable<string>;
  written?: Iterable<string>;
};

export type MindStonePiCompactionPreparation = {
  messagesToSummarize?: MindStonePiContextMessage[];
  turnPrefixMessages?: MindStonePiContextMessage[];
  firstKeptEntryId?: string;
  tokensBefore?: number;
  fileOps?: MindStonePiFileOperations;
  /** The summary of the compaction before this one: Pi's update prompt asks the model to keep all of it. */
  previousSummary?: string;
  settings?: { reserveTokens?: number; keepRecentTokens?: number };
};

/** An entry of the session's branch, as far as the compaction handlers read one. */
export type MindStonePiBranchEntry = {
  type?: string;
  summary?: unknown;
  fromHook?: unknown;
  usage?: { output?: unknown };
  details?: { readFiles?: unknown; modifiedFiles?: unknown };
};

export type MindStonePiSessionBeforeCompactEvent = {
  type: "session_before_compact";
  preparation?: MindStonePiCompactionPreparation;
  branchEntries?: MindStonePiBranchEntry[];
  customInstructions?: string;
  /** What started it: a manual compact (the gateway's own), the threshold, or overflow recovery. */
  reason?: "manual" | "threshold" | "overflow";
  signal?: AbortSignal;
};

export type MindStonePiSessionBeforeCompactContext = {
  model?: unknown;
  modelRegistry?: {
    getApiKey?: (model: unknown) => Promise<unknown> | unknown;
  };
  sessionManager?: { getSessionId?(): string };
};

export type MindStonePiCompactionSafeguardResult = {
  compaction: {
    summary: string;
    firstKeptEntryId?: string;
    tokensBefore?: number;
    usage?: unknown;
    details: {
      readFiles: string[];
      modifiedFiles: string[];
      /** How the gateway's compaction handler wrote this summary (#642): read by the gateway's log line. */
      mindstone?: MindStoneCompactionRecord;
    };
  };
};

export type MindStonePiSessionBeforeCompactHandler = (
  event: MindStonePiSessionBeforeCompactEvent,
  ctx: MindStonePiSessionBeforeCompactContext,
) => MindStonePiSessionBeforeCompactResult | undefined | Promise<MindStonePiSessionBeforeCompactResult | undefined>;

export type MindStonePiSessionBeforeCompactResult = MindStonePiCompactionSafeguardResult | { cancel: true };

type PruneUnit = {
  indexes: number[];
  tokens: number;
  forced: boolean;
};

function textFromContent(content: unknown): string {
  if (typeof content === "string") return content;
  if (!Array.isArray(content)) return content === undefined || content === null ? "" : JSON.stringify(content);
  return content
    .map((part) => {
      if (typeof part === "string") return part;
      if (!part || typeof part !== "object") return "";
      const record = part as Record<string, unknown>;
      return typeof record.text === "string" ? record.text : "";
    })
    .filter(Boolean)
    .join("\n");
}

function compactIterableStrings(value: Iterable<string> | undefined): string[] {
  return [...(value ?? [])].filter((item) => item.trim()).sort();
}

function computeFileLists(fileOps: MindStonePiFileOperations | undefined): { readFiles: string[]; modifiedFiles: string[] } {
  const modified = new Set([...compactIterableStrings(fileOps?.edited), ...compactIterableStrings(fileOps?.written)]);
  const readFiles = compactIterableStrings(fileOps?.read).filter((file) => !modified.has(file));
  return { readFiles, modifiedFiles: [...modified].sort() };
}

function formatFileOperations(readFiles: string[], modifiedFiles: string[]): string {
  const sections: string[] = [];
  if (readFiles.length > 0) sections.push(`<read-files>\n${readFiles.join("\n")}\n</read-files>`);
  if (modifiedFiles.length > 0) sections.push(`<modified-files>\n${modifiedFiles.join("\n")}\n</modified-files>`);
  return sections.length > 0 ? `\n\n${sections.join("\n\n")}` : "";
}

function normalizeWhitespace(text: string): string {
  return text.replace(/\s+/g, " ").trim();
}

function truncateText(text: string, maxChars: number): string {
  return text.length <= maxChars ? text : `${text.slice(0, Math.max(0, maxChars - 3))}...`;
}

function formatToolFailures(messages: readonly MindStonePiContextMessage[]): string {
  const lines: string[] = [];
  const seen = new Set<string>();
  for (const message of messages) {
    if (message.role !== "toolResult" || message.isError !== true) continue;
    const toolCallId = typeof message.toolCallId === "string" ? message.toolCallId : "";
    if (!toolCallId || seen.has(toolCallId)) continue;
    seen.add(toolCallId);
    const toolName = typeof message.toolName === "string" && message.toolName.trim() ? message.toolName : "tool";
    const details = message.details && typeof message.details === "object" ? message.details as Record<string, unknown> : undefined;
    const status = typeof details?.status === "string" ? details.status : undefined;
    const exitCode = typeof details?.exitCode === "number" && Number.isFinite(details.exitCode) ? details.exitCode : undefined;
    const meta = [status ? `status=${status}` : undefined, exitCode !== undefined ? `exitCode=${exitCode}` : undefined].filter(Boolean).join(" ");
    const summary = truncateText(normalizeWhitespace(textFromContent(message.content)) || (meta ? "failed" : "failed (no output)"), 240);
    lines.push(`- ${toolName}${meta ? ` (${meta})` : ""}: ${summary}`);
    if (lines.length >= 8) break;
  }
  return lines.length > 0 ? `\n\n## Tool Failures\n${lines.join("\n")}` : "";
}

/** Pi's own estimate of an image (vendor/pi/packages/ai/src/utils/estimate.ts, ESTIMATED_IMAGE_CHARS). */
const IMAGE_CHARS = 4_800;
/** Pi keeps this many tokens free beyond the reply when it sets a request's reply budget (simple-options.ts). */
export const PI_CONTEXT_SAFETY_TOKENS = 4_096;
/** The margin on characters / 4 until the provider's own count has been seen for this session and model. */
export const WINDOW_FIXED_MARGIN = 1.1;
/** A calibrated margin stays in [1.0, 1.5]: it only raises the count, and never by more than half. */
const WINDOW_MARGIN_MIN = 1;
const WINDOW_MARGIN_MAX = 1.5;
/** The reply's reservation is at most this share of the window (see replyReservation). */
export const WINDOW_REPLY_SHARE_MAX = 0.25;

/**
 * The characters of a message the provider is sent: text, thinking, tool calls (name and arguments), images, and the
 * text Pi sends for its own message kinds (a compaction or branch summary's `summary`, a shell run's command and output;
 * vendor/pi/packages/coding-agent/src/core/messages.ts).
 */
export function windowMessageChars(message: MindStonePiContextMessage): number {
  const content = message.content;
  let chars = typeof message.role === "string" ? message.role.length : 0;
  if (typeof message.summary === "string") chars += message.summary.length;
  if (message.role === "bashExecution") chars += String(message.command ?? "").length + String(message.output ?? "").length;
  if (typeof content === "string") return chars + content.length;
  if (!Array.isArray(content)) return chars + (content === undefined || content === null ? 0 : JSON.stringify(content).length);
  for (const part of content) {
    if (typeof part === "string") { chars += part.length; continue; }
    if (!part || typeof part !== "object") continue;
    const record = part as Record<string, unknown>;
    if (record.type === "image") chars += IMAGE_CHARS;
    else if (typeof record.text === "string") chars += record.text.length;
    else if (typeof record.thinking === "string") chars += record.thinking.length;
    else if (record.type === "toolCall") chars += String(record.name ?? "").length + JSON.stringify(record.arguments ?? {}).length;
    else chars += JSON.stringify(record).length;
  }
  return chars;
}

function estimateMessageTokens(message: MindStonePiContextMessage): number {
  return Math.ceil(windowMessageChars(message) / 4) + 4;
}

/**
 * The reply's reservation: the model's maxTokens, at most a quarter of the window. Pi asks for maxTokens but
 * lowers it to what is left (window - its estimate of the request - 4,096; vendor/pi/packages/ai/src/api/
 * simple-options.ts, clampMaxTokensToContext), so a model registered with maxTokens near the window never gets
 * that much anyway; reserving it in full would leave no room for the conversation. A quarter keeps at least
 * about two thirds of the window for the conversation at the ceiling and covers the common defaults (16,384 on
 * a 128,000 window is 12.8%; 8,192 on 32,768 is 25%).
 */
export function replyReservation(maxTokens: number | undefined, contextWindowTokens: number): number {
  const asked = typeof maxTokens === "number" && Number.isFinite(maxTokens) && maxTokens > 0 ? Math.floor(maxTokens) : 0;
  return Math.min(asked, Math.floor(contextWindowTokens * WINDOW_REPLY_SHARE_MAX));
}

/**
 * The model a sliding_window session runs with (#519 review): its maxTokens lowered to the window's reservation when
 * the cap makes it smaller. Pi asks for maxTokens and treats a reply that stops at `length` below maxTokens as a sign
 * of context pressure, answering with an overflow compaction (a summary) and a retry (vendor/pi/packages/ai/src/utils/
 * overflow.ts, isRecoverableLength; agent-session.ts, _checkCompaction). With the budget equal to what the window
 * reserved, a reply that fills it stops at maxTokens: a long reply is cut there, as at any provider's limit, and the
 * conversation isn't summarized. The window keeps that much free, so Pi's clamp doesn't lower it further.
 */
export function windowSessionModel<T extends { maxTokens?: number; contextWindow?: number }>(model: T, contextManagement?: ContextManagementPolicy): T {
  if (resolveContextManagementPolicy(contextManagement).mode !== "sliding_window") return model;
  const window = typeof model.contextWindow === "number" ? model.contextWindow : 0;
  const asked = typeof model.maxTokens === "number" ? model.maxTokens : 0;
  if (window <= 0 || asked <= 0) return model;
  const reserved = replyReservation(asked, window);
  return reserved > 0 && reserved < asked ? { ...model, maxTokens: reserved } : model;
}

/** What the window counts for one request besides its messages. */
export type WindowRequestCounts = {
  systemTokens: number;
  toolTokens: number;
  replyTokens: number;
  margin: number;
  marginSource: "calibrated" | "fixed";
};

function windowUsed(messageTokens: number, counts: WindowRequestCounts): number {
  return Math.ceil((counts.systemTokens + counts.toolTokens + messageTokens) * counts.margin) + counts.replyTokens + PI_CONTEXT_SAFETY_TOKENS;
}

function protectedIndexes(messages: MindStonePiContextMessage[], minRecentMessages: number): Set<number> {
  const protectedSet = new Set<number>();
  const recentStart = Math.max(0, messages.length - minRecentMessages);
  for (let index = recentStart; index < messages.length; index += 1) protectedSet.add(index);
  messages.forEach((message, index) => {
    if (message.role === "system" || message.role === "custom") protectedSet.add(index);
  });
  return protectedSet;
}

function buildPruneUnits(messages: MindStonePiContextMessage[], forcedIndexes: Set<number>): PruneUnit[] {
  const units: PruneUnit[] = [];
  let current: number[] = [];

  const flush = () => {
    if (current.length === 0) return;
    units.push({
      indexes: current,
      tokens: current.reduce((total, index) => total + estimateMessageTokens(messages[index]!), 0),
      forced: current.some((index) => forcedIndexes.has(index)),
    });
    current = [];
  };

  messages.forEach((message, index) => {
    if (message.role === "system" || message.role === "custom") {
      flush();
      current = [index];
      flush();
      return;
    }

    if (message.role === "user") {
      flush();
      current = [index];
      return;
    }

    current.push(index);
  });
  flush();

  return units;
}

export type WindowCut = {
  messages: MindStonePiContextMessage[];
  messagesBefore: number;
  messagesAfter: number;
  usedBefore: number;
  usedAfter: number;
  messageTokensAfter: number;
};

/**
 * The sliding window (#509, #519): what a request counts is everything the provider counts, the system prompt,
 * the tool schemas and the messages (characters / 4, times the margin), plus the reply's reservation and Pi's own
 * 4,096. At ceilingPercent of the window the oldest turns are left out until it is at floorPercent, always keeping
 * the newest minRecentMessages. A request the protected messages alone put over the window goes out as it is,
 * and Pi's overflow recovery handles it.
 */
export function pruneMessagesForPolicy(
  messages: MindStonePiContextMessage[],
  contextWindowTokens: number,
  policy: ResolvedSlidingWindowContextPolicy,
  counts: WindowRequestCounts = { systemTokens: 0, toolTokens: 0, replyTokens: 0, margin: 1, marginSource: "fixed" },
): WindowCut | undefined {
  if (!Number.isFinite(contextWindowTokens) || contextWindowTokens <= 0) return undefined;
  const messageTokens = messages.reduce((total, message) => total + estimateMessageTokens(message), 0);
  const usedBefore = windowUsed(messageTokens, counts);
  if ((usedBefore / contextWindowTokens) * 100 < policy.ceilingPercent) return undefined;

  const forcedIndexes = protectedIndexes(messages, policy.minRecentMessages);
  const units = buildPruneUnits(messages, forcedIndexes);
  const keptUnits = [...units];
  const floorTokens = Math.floor(contextWindowTokens * (policy.floorPercent / 100));
  let currentTokens = messageTokens;
  let pruned = false;

  for (let index = 0; index < keptUnits.length && windowUsed(currentTokens, counts) > floorTokens;) {
    const unit = keptUnits[index]!;
    if (unit.forced) {
      index += 1;
      continue;
    }
    currentTokens -= unit.tokens;
    keptUnits.splice(index, 1);
    pruned = true;
  }

  if (!pruned) return undefined;
  const keptIndexes = new Set(keptUnits.flatMap((unit) => unit.indexes));
  const kept = messages.filter((_, index) => keptIndexes.has(index));
  return { messages: kept, messagesBefore: messages.length, messagesAfter: kept.length, usedBefore, usedAfter: windowUsed(currentTokens, counts), messageTokensAfter: currentTokens };
}

/**
 * Pi sets a request's reply budget from the last assistant message's usage plus what follows it (vendor/pi/
 * packages/ai/src/utils/estimate.ts, estimateContextTokens). After a cut that usage still measures the larger
 * request from before the cut, and Pi lowers the reply's budget, to 1 token at worst. On the request the window
 * cut, and only there, the last kept assistant message with usage carries the window's own count of what is sent
 * up to it (system prompt, tools and messages, with the margin). Only the outgoing copy changes, never the session.
 */
function withCurrentUsage(messages: MindStonePiContextMessage[], counts: WindowRequestCounts): MindStonePiContextMessage[] {
  let lastWithUsage = -1;
  messages.forEach((message, index) => {
    // The message Pi's estimate starts from: an assistant reply that ended normally, with counts.
    if (message.role === "assistant" && message.stopReason !== "error" && message.stopReason !== "aborted" && providerPromptTokens(message) > 0) lastWithUsage = index;
  });
  if (lastWithUsage === -1) return messages;
  const upTo = messages.slice(0, lastWithUsage + 1).reduce((total, message) => total + estimateMessageTokens(message), 0);
  const tokens = Math.ceil((counts.systemTokens + counts.toolTokens + upTo) * counts.margin);
  const out = messages.slice();
  const original = out[lastWithUsage]!;
  out[lastWithUsage] = { ...original, usage: { ...(original.usage as Record<string, unknown>), input: tokens, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: tokens } };
  return out;
}

/**
 * The margin, one calibration slot per session (#519): the provider's own count of the last request this window
 * sent, over the window's characters / 4 for it, kept in [1.0, 1.5]; the fixed 1.10 until that has been seen, after
 * a gateway restart and after a model switch. When a reply comes back with no usage, the last calibrated value is
 * kept. In memory only.
 */
const lastRequests = new Map<string, { modelKey: string; estimate: number; seenReply: number; margin?: number }>();
const LAST_REQUESTS_MAX = 2_000;

function providerPromptTokens(message: MindStonePiContextMessage): number {
  const usage = message.usage as Record<string, unknown> | undefined;
  if (!usage) return 0;
  const n = (key: string) => (typeof usage[key] === "number" && Number.isFinite(usage[key]) ? (usage[key] as number) : 0);
  return n("input") + n("cacheRead") + n("cacheWrite");
}

/** When the newest assistant reply among the messages was written (0 if none). */
function newestReplyTime(messages: MindStonePiContextMessage[]): number {
  const reply = [...messages].reverse().find((message) => message.role === "assistant");
  return reply && typeof reply.timestamp === "number" && Number.isFinite(reply.timestamp) ? reply.timestamp : 0;
}

function windowMargin(sessionKey: string | undefined, modelKey: string, messages: MindStonePiContextMessage[]): { margin: number; source: "calibrated" | "fixed" } {
  const last = sessionKey ? lastRequests.get(sessionKey) : undefined;
  if (!last) return { margin: WINDOW_FIXED_MARGIN, source: "fixed" };
  // A ratio learned on one model's tokenizer isn't reused after a switch.
  if (last.modelKey !== modelKey) return { margin: WINDOW_FIXED_MARGIN, source: "fixed" };
  const reply = [...messages].reverse().find((message) => message.role === "assistant");
  const replyModel = reply && typeof reply.provider === "string" && typeof reply.model === "string" ? `${reply.provider}/${reply.model}` : undefined;
  // Only a reply newer than the last request's newest is that request's answer. After a retry (Pi drops a failed
  // attempt) the newest reply is still the one the last request already had: its count belongs to an older request.
  const answered = Boolean(reply) && newestReplyTime(messages) > last.seenReply;
  const counted = reply && answered && (replyModel === undefined || replyModel === modelKey) ? providerPromptTokens(reply) : 0;
  if (counted > 0 && last.estimate > 0) {
    const margin = Math.min(WINDOW_MARGIN_MAX, Math.max(WINDOW_MARGIN_MIN, counted / last.estimate));
    last.margin = margin;
    return { margin, source: "calibrated" };
  }
  return last.margin !== undefined ? { margin: last.margin, source: "calibrated" } : { margin: WINDOW_FIXED_MARGIN, source: "fixed" };
}

function rememberRequest(sessionKey: string | undefined, modelKey: string, estimate: number, seenReply: number): void {
  if (!sessionKey) return;
  const previous = lastRequests.get(sessionKey);
  lastRequests.delete(sessionKey);
  lastRequests.set(sessionKey, { modelKey, estimate, seenReply, ...(previous?.modelKey === modelKey && previous.margin !== undefined ? { margin: previous.margin } : {}) });
  if (lastRequests.size > LAST_REQUESTS_MAX) lastRequests.delete(lastRequests.keys().next().value as string);
}

function toolSchemaTokens(api: MindStonePiExtensionApi): number {
  const active = new Set(api.getActiveTools?.() ?? []);
  const tools = (api.getAllTools?.() ?? []).filter((tool) => active.has(tool.name));
  if (tools.length === 0) return 0;
  return Math.ceil(JSON.stringify(tools.map((tool) => ({ name: tool.name, description: tool.description ?? "", parameters: tool.parameters ?? {} }))).length / 4);
}

export function createMindStoneContextPruningExtension(
  contextManagement?: ContextManagementPolicy,
): MindStonePiExtensionFactory | undefined {
  const policy = resolveContextManagementPolicy(contextManagement);
  if (policy.mode !== "sliding_window") return undefined;

  return (api: MindStonePiExtensionApi): void => {
    api.on("context", (event, ctx) => {
      const contextWindow = ctx.model?.contextWindow ?? 0;
      const modelKey = `${ctx.model?.provider ?? ""}/${ctx.model?.id ?? ""}`;
      let sessionKey: string | undefined;
      try {
        sessionKey = ctx.sessionManager?.getSessionId?.();
      } catch {
        sessionKey = undefined;
      }
      let systemPrompt = "";
      try {
        systemPrompt = ctx.getSystemPrompt?.() ?? "";
      } catch {
        systemPrompt = "";
      }
      const { margin, source } = windowMargin(sessionKey, modelKey, event.messages);
      const counts: WindowRequestCounts = {
        systemTokens: Math.ceil(systemPrompt.length / 4),
        toolTokens: toolSchemaTokens(api),
        replyTokens: replyReservation(ctx.model?.maxTokens, contextWindow),
        margin,
        marginSource: source,
      };
      const cut = pruneMessagesForPolicy(event.messages, contextWindow, policy, counts);
      const sent = cut ? cut.messages : event.messages;
      const sentMessageTokens = cut ? cut.messageTokensAfter : sent.reduce((total, message) => total + estimateMessageTokens(message), 0);
      rememberRequest(sessionKey, modelKey, counts.systemTokens + counts.toolTokens + sentMessageTokens, newestReplyTime(event.messages));
      if (!cut) return undefined;
      // One line per cut: what QA reads to see the window at work (#519).
      console.info(`[mindstone] [window] left out ${cut.messagesBefore - cut.messagesAfter} of ${cut.messagesBefore} messages: estimated ${cut.usedAfter} of ${contextWindow} (system ${counts.systemTokens}, tools ${counts.toolTokens}, messages ${cut.messageTokensAfter}, reply ${counts.replyTokens}; margin ${counts.marginSource} ${counts.margin.toFixed(2)})`);
      return { messages: withCurrentUsage(cut.messages, counts) };
    });
  };
}

/** Earlier user messages' images are replaced by a note before each model call (#228; turn-images.ts). */
export function createMindStoneEarlierImagesExtension(): MindStonePiExtensionFactory {
  return (api: MindStonePiExtensionApi): void => {
    api.on("context", (event) => {
      const messages = withoutEarlierUserImages(event.messages);
      return messages ? { messages } : undefined;
    });
  };
}

/**
 * Pi's threshold compaction is cancelled:
 * - in sliding_window mode (#509), so the sliding window decides what is left out. Pi's threshold counts the
 *   system prompt and tools against a fixed reserve, so on most models it fired before the window's ceiling
 *   and the default mode summarized instead of dropping;
 * - with routing.pi.compaction.enabled: false (#507).
 * Pi's overflow recovery (a request the model refused as too long is summarized and retried) and a manual
 * compact (the gateway's own) still run, so a request the window can't bring under the limit doesn't end in
 * a hard context error.
 */
export function createMindStoneThresholdCompactionOffExtension(
  compaction?: MindStonePiCompactionConfig,
  contextManagement?: ContextManagementPolicy,
): MindStonePiExtensionFactory | undefined {
  if (compaction?.enabled !== false && resolveContextManagementPolicy(contextManagement).mode !== "sliding_window") return undefined;
  return (api: MindStonePiExtensionApi): void => {
    api.on("session_before_compact", (event) => (event.reason === "threshold" ? { cancel: true } : undefined));
  };
}

export function createMindStoneCompactionSafeguardExtension(
  compaction?: MindStonePiCompactionConfig,
): MindStonePiExtensionFactory | undefined {
  if (compaction?.safeguardFallback !== true) return undefined;

  return (api: MindStonePiExtensionApi): void => {
    api.on("session_before_compact", async (event, ctx) => {
      if (ctx.model && typeof ctx.modelRegistry?.getApiKey === "function") {
        const apiKey = await ctx.modelRegistry.getApiKey(ctx.model);
        if (apiKey) return undefined;
      }

      const preparation = event.preparation;
      const { readFiles, modifiedFiles } = computeFileLists(preparation?.fileOps);
      const messages = [
        ...(preparation?.messagesToSummarize ?? []),
        ...(preparation?.turnPrefixMessages ?? []),
      ];
      const summary = [
        "Summary unavailable because Pi compaction had no authenticated model context. Older messages were truncated by MindStone-Agent's fallback safeguard.",
        formatToolFailures(messages),
        formatFileOperations(readFiles, modifiedFiles),
      ].join("");

      return {
        compaction: {
          summary,
          firstKeptEntryId: preparation?.firstKeptEntryId,
          tokensBefore: preparation?.tokensBefore,
          details: { readFiles, modifiedFiles },
        },
      };
    });
  };
}

/**
 * How the gateway's compaction handler wrote a compaction (#642), kept in the entry's `details.mindstone` and read by
 * the gateway's log line. Token counts are at the provider's ratio (summaryTokens).
 */
export type MindStoneCompactionRecord = {
  /** "model": the model's summary was kept. "fallback": this summary was written with no model call. */
  path: "model" | "fallback";
  /** A shorter history was asked for, because the earlier summary's history was over half its budget. */
  condensed: boolean;
  /** Why the fallback was used: the summary failed, it was over its budget, or it was asked to condense and didn't. */
  cause?: "summary_failed" | "over_budget" | "not_shorter";
  previousHistoryTokens: number;
  historyTokens?: number;
  turnPrefixTokens?: number;
  historyBudget: number;
  turnPrefixBudget: number;
  /** What the fallback left out, by kind: counts only. */
  leftOut?: { messages: number; user: number; assistant: number; toolResults: number; other: number; currentTurn: number };
};

/** Pi's CompactionResult (vendor/pi/packages/coding-agent/src/core/compaction/compaction.ts), as far as it is read here. */
export type MindStonePiCompactionResult = {
  summary: string;
  firstKeptEntryId?: string;
  tokensBefore?: number;
  usage?: { output?: unknown };
  details?: { readFiles?: unknown; modifiedFiles?: unknown };
};

/**
 * What a compaction needs from the session it runs in (#642). `summarize` is Pi's own `compact()`, given the session's
 * stream function (so the gateway's guards on every model call apply to it), the session's auth, thinking level and
 * retry settings, as Pi's default compaction is. `noteFailure` hands the failed summary's message to the gateway's log
 * line, in memory only: a provider's words are never written into the session. Bound by the executor once the
 * session exists, for as long as it runs.
 */
export type MindStoneCompactionRuntime = {
  summarize(input: { model: unknown; preparation: MindStonePiCompactionPreparation; customInstructions?: string; signal?: AbortSignal }): Promise<MindStonePiCompactionResult>;
  noteFailure?(message: string): void;
};

const compactionRuntimes = new Map<string, MindStoneCompactionRuntime>();

/** Binds a session's compaction runtime by its session id; the returned function unbinds it. */
export function bindMindStoneCompactionRuntime(sessionId: string | undefined, runtime: MindStoneCompactionRuntime): () => void {
  if (!sessionId) return () => undefined;
  compactionRuntimes.set(sessionId, runtime);
  return () => {
    if (compactionRuntimes.get(sessionId) === runtime) compactionRuntimes.delete(sessionId);
  };
}

/** Pi's reserve when no setting gives one (vendor/pi/packages/coding-agent/src/core/settings-manager.ts). */
const PI_DEFAULT_RESERVE_TOKENS = 16_384;
/** How Pi joins a split turn's two summaries (compaction.ts, compact()). */
export const SPLIT_TURN_MARKER = "\n\n---\n\n**Turn Context (split turn):**\n\n";
/** The start of the line the fallback adds. A later summary's history is measured without it. */
export const FALLBACK_NOTE_PREFIX = "[Left out without a summary";
/** The sentence the condense ask starts with. */
export const CONDENSE_ASK_START = "The previous summary is long.";

/**
 * A summary's parts: the history (the text before Pi's split-turn marker, or all of it when there is none) and the
 * turn prefix after the marker. Pi's file lists, appended after the model's text (formatFileOperations), and the
 * fallback's own lines are left out of both: they are not what the model writes.
 */
export function summaryParts(summary: string | undefined): { history: string; turnPrefix: string; split: boolean } {
  let text = summary ?? "";
  for (;;) {
    const at = text.lastIndexOf(`\n\n${FALLBACK_NOTE_PREFIX}`);
    if (at >= 0 && !text.slice(at + 2).includes("\n")) {
      text = text.slice(0, at);
      continue;
    }
    if (text.startsWith(FALLBACK_NOTE_PREFIX) && !text.includes("\n")) text = "";
    break;
  }
  // Pi writes <read-files> then <modified-files>, each only when it has files.
  for (const tag of ["modified-files", "read-files"]) {
    if (!text.endsWith(`\n</${tag}>`)) continue;
    const start = text.lastIndexOf(`\n\n<${tag}>\n`);
    if (start >= 0) text = text.slice(0, start);
  }
  const at = text.indexOf(SPLIT_TURN_MARKER);
  return at >= 0
    ? { history: text.slice(0, at), turnPrefix: text.slice(at + SPLIT_TURN_MARKER.length), split: true }
    : { history: text, turnPrefix: "", split: false };
}

/**
 * Tokens at the provider's ratio: characters / 4 times what the provider counted for a summary over that summary's
 * own characters / 4. A summary's recorded usage counts the model's output, so the ratio is the provider's.
 */
export function summaryTokens(chars: number, ratio: number): number {
  return Math.ceil((chars / 4) * ratio);
}

function providerRatio(output: unknown, summary: unknown): number | undefined {
  const counted = typeof output === "number" && Number.isFinite(output) ? output : 0;
  const parts = summaryParts(typeof summary === "string" ? summary : "");
  const chars = parts.history.length + parts.turnPrefix.length;
  return counted > 0 && chars > 0 ? counted / (chars / 4) : undefined;
}

/** The session's ratio: from the newest compaction that recorded the provider's count of its summary. */
function sessionSummaryRatio(branch: MindStonePiBranchEntry[] | undefined): number | undefined {
  for (const entry of [...(branch ?? [])].reverse()) {
    if (entry.type !== "compaction") continue;
    const ratio = providerRatio(entry.usage?.output, entry.summary);
    if (ratio !== undefined) return ratio;
  }
  return undefined;
}

/** The summaries' budgets as Pi computes them (compaction.ts): history 0.8 x reserve, turn prefix 0.5 x reserve, each at most maxTokens. */
export function summaryBudgets(reserveTokens: number, maxTokens: number | undefined): { history: number; turnPrefix: number } {
  const cap = typeof maxTokens === "number" && Number.isFinite(maxTokens) && maxTokens > 0 ? maxTokens : Number.POSITIVE_INFINITY;
  return { history: Math.min(Math.floor(0.8 * reserveTokens), cap), turnPrefix: Math.min(Math.floor(0.5 * reserveTokens), cap) };
}

/** What the update is asked for when the earlier history is over half its budget (Pi adds it as "Additional focus"). */
export function condenseAsk(previousTokens: number, budget: number): string {
  return [
    CONDENSE_ASK_START,
    `Its history is about ${previousTokens} tokens, and this summary may use at most ${budget}.`,
    "Condense it: keep the goal, the constraints, the decisions, the open work and every exact path, name and error still needed, and merge or drop the detail of older finished work.",
    `Write the history shorter than the previous summary's, within about ${Math.floor(budget / 2)} tokens.`,
  ].join(" ");
}

/**
 * The file lists Pi carries from one compaction to the next: Pi reads the previous compaction's lists only when Pi
 * wrote it (compaction.ts, extractFileOperations), and this handler writes every compaction it runs, so it carries them.
 */
function carryEarlierFileLists(preparation: MindStonePiCompactionPreparation, branch: MindStonePiBranchEntry[] | undefined): void {
  const previous = [...(branch ?? [])].reverse().find((entry) => entry.type === "compaction");
  if (!previous || previous.fromHook !== true || !preparation.fileOps) return;
  const add = (target: unknown, values: unknown): void => {
    const set = target as { add?: (value: string) => void } | undefined;
    if (typeof set?.add !== "function" || !Array.isArray(values)) return;
    for (const value of values) if (typeof value === "string") set.add(value);
  };
  add(preparation.fileOps.read, previous.details?.readFiles);
  add(preparation.fileOps.edited, previous.details?.modifiedFiles);
}

function countLeftOut(preparation: MindStonePiCompactionPreparation): NonNullable<MindStoneCompactionRecord["leftOut"]> {
  const history = preparation.messagesToSummarize ?? [];
  const currentTurn = preparation.turnPrefixMessages ?? [];
  const counts = { messages: 0, user: 0, assistant: 0, toolResults: 0, other: 0, currentTurn: currentTurn.length };
  for (const message of [...history, ...currentTurn]) {
    counts.messages += 1;
    if (message.role === "user") counts.user += 1;
    else if (message.role === "assistant") counts.assistant += 1;
    else if (message.role === "toolResult") counts.toolResults += 1;
    else counts.other += 1;
  }
  return counts;
}

const FALLBACK_CAUSE_TEXT: Record<NonNullable<MindStoneCompactionRecord["cause"]>, string> = {
  summary_failed: "the summary could not be written",
  over_budget: "the summary was longer than its room",
  not_shorter: "the summary did not condense the earlier one",
};

/** The fallback's line: what was left out, in counts and kinds, never their content. */
export function fallbackNote(cause: NonNullable<MindStoneCompactionRecord["cause"]>, leftOut: NonNullable<MindStoneCompactionRecord["leftOut"]>): string {
  const kinds = [`${leftOut.user} from the user`, `${leftOut.assistant} from the assistant`, `${leftOut.toolResults} tool results`];
  if (leftOut.other > 0) kinds.push(`${leftOut.other} other`);
  const current = leftOut.currentTurn > 0 ? `, ${leftOut.currentTurn} of them from the turn in progress` : "";
  return `${FALLBACK_NOTE_PREFIX} (${FALLBACK_CAUSE_TEXT[cause]}): ${leftOut.messages} earlier messages (${kinds.join(", ")})${current}.]`;
}

/**
 * The compaction written with no model call (#642): the summary of the compaction before it, unchanged, and one line
 * naming what was left out. Nothing summarized earlier is lost, the oldest messages go as Pi's cut chose them (the
 * oldest of the turn in progress too, when the cut falls inside it), and Pi then carries on or retries the turn.
 */
function fallbackCompaction(
  preparation: MindStonePiCompactionPreparation,
  record: MindStoneCompactionRecord,
  cause: NonNullable<MindStoneCompactionRecord["cause"]>,
): MindStonePiCompactionSafeguardResult {
  const { readFiles, modifiedFiles } = computeFileLists(preparation.fileOps);
  const leftOut = countLeftOut(preparation);
  const note = fallbackNote(cause, leftOut);
  const previous = preparation.previousSummary;
  const summary = previous ? `${previous}\n\n${note}` : note;
  return {
    compaction: {
      summary,
      firstKeptEntryId: preparation.firstKeptEntryId,
      tokensBefore: preparation.tokensBefore,
      details: { readFiles, modifiedFiles, mindstone: { ...record, path: "fallback", cause, leftOut } },
    },
  };
}

/**
 * The measured check on a summary the model wrote (#642). It fails the attempt when the summary is over its budget, or
 * when a shorter history was asked for and the new history is not shorter than the previous one. Both are measured at
 * the provider's ratio for this summary (its usage over its characters / 4), so "shorter" compares characters.
 */
function checkSummary(
  result: MindStonePiCompactionResult,
  record: MindStoneCompactionRecord,
  previousHistoryChars: number,
  fallbackRatio: number,
): NonNullable<MindStoneCompactionRecord["cause"]> | undefined {
  const parts = summaryParts(result.summary);
  const ratio = providerRatio(result.usage?.output, result.summary) ?? fallbackRatio;
  record.historyTokens = summaryTokens(parts.history.length, ratio);
  if (parts.split) record.turnPrefixTokens = summaryTokens(parts.turnPrefix.length, ratio);
  const overBudget = record.historyTokens > record.historyBudget || (record.turnPrefixTokens ?? 0) > record.turnPrefixBudget;
  if (overBudget) return "over_budget";
  if (record.condensed && record.historyTokens >= summaryTokens(previousHistoryChars, ratio)) return "not_shorter";
  return undefined;
}

/**
 * The gateway's compaction handler (#642). It runs Pi's own compaction for every summary that reaches it (overflow
 * recovery, threshold compaction where it is on, the gateway's own compact), and:
 * - when the earlier summary's history is over half its budget, asks for a condensed history (Pi's update prompt asks
 *   the model to keep all of the earlier summary, so without this it grows with each compaction until it can't be
 *   written within its budget, and every compaction after that fails);
 * - measures the summary it gets (checkSummary);
 * - when the summary fails or fails the check, writes the compaction itself with no model call (fallbackCompaction),
 *   so a conversation never stays at a full window with nothing compacting it.
 * After Pi's threshold cancel (sliding_window: that compaction never reaches it) and before the no-key safeguard (which
 * answers when there is no key). Without a bound runtime (a session the executor didn't bind), Pi compacts as before.
 */
export function createMindStoneCompactionExtension(compaction?: MindStonePiCompactionConfig): MindStonePiExtensionFactory {
  return (api: MindStonePiExtensionApi): void => {
    api.on("session_before_compact", async (event, ctx) => {
      let sessionId: string | undefined;
      try {
        sessionId = ctx.sessionManager?.getSessionId?.();
      } catch {
        sessionId = undefined;
      }
      const runtime = sessionId ? compactionRuntimes.get(sessionId) : undefined;
      const preparation = event.preparation;
      if (!runtime || !preparation || !ctx.model) return undefined;
      if (compaction?.safeguardFallback === true && typeof ctx.modelRegistry?.getApiKey === "function" && !(await ctx.modelRegistry.getApiKey(ctx.model))) return undefined;
      carryEarlierFileLists(preparation, event.branchEntries);
      const reserve = typeof preparation.settings?.reserveTokens === "number" && preparation.settings.reserveTokens > 0 ? preparation.settings.reserveTokens : PI_DEFAULT_RESERVE_TOKENS;
      const budgets = summaryBudgets(reserve, (ctx.model as { maxTokens?: number }).maxTokens);
      const ratio = sessionSummaryRatio(event.branchEntries) ?? 1;
      const previous = summaryParts(preparation.previousSummary);
      const previousHistoryTokens = summaryTokens(previous.history.length, ratio);
      const condensed = previous.history.length > 0 && previousHistoryTokens > budgets.history / 2;
      const record: MindStoneCompactionRecord = { path: "model", condensed, previousHistoryTokens, historyBudget: budgets.history, turnPrefixBudget: budgets.turnPrefix };
      const failed = (cause: NonNullable<MindStoneCompactionRecord["cause"]>): MindStonePiCompactionSafeguardResult | undefined => fallbackCompaction(preparation, record, cause);
      const asks = [event.customInstructions, condensed ? condenseAsk(previousHistoryTokens, budgets.history) : undefined].filter((text): text is string => Boolean(text));
      let result: MindStonePiCompactionResult;
      try {
        result = await runtime.summarize({ model: ctx.model, preparation, customInstructions: asks.length > 0 ? asks.join("\n\n") : undefined, signal: event.signal });
      } catch (error) {
        // A stopped compaction stays stopped: Pi sees the abort and writes nothing.
        if (event.signal?.aborted) return undefined;
        runtime.noteFailure?.(error instanceof Error ? error.message : String(error));
        return failed("summary_failed");
      }
      const cause = checkSummary(result, record, previous.history.length, ratio);
      if (cause) return failed(cause);
      const details = result.details ?? {};
      return {
        compaction: {
          summary: result.summary,
          firstKeptEntryId: result.firstKeptEntryId ?? preparation.firstKeptEntryId,
          tokensBefore: result.tokensBefore ?? preparation.tokensBefore,
          usage: result.usage,
          details: {
            readFiles: Array.isArray(details.readFiles) ? details.readFiles.filter((file): file is string => typeof file === "string") : [],
            modifiedFiles: Array.isArray(details.modifiedFiles) ? details.modifiedFiles.filter((file): file is string => typeof file === "string") : [],
            mindstone: record,
          },
        },
      };
    });
  };
}

export function buildMindStonePiExtensionFactories(
  options: MindStonePiExtensionFactoryOptions = {},
): MindStonePiExtensionFactory[] {
  if (options.noExtensions) return [];
  return [
    createMindStoneEarlierImagesExtension(),
    createMindStoneContextPruningExtension(options.contextManagement),
    // Before the safeguard: a cancelled compaction needs no fallback summary.
    createMindStoneThresholdCompactionOffExtension(options.compaction, options.contextManagement),
    // After the cancel (a cancelled compaction is never run) and before the safeguard (Pi keeps the last handler's
    // compaction, so with no key the safeguard's stands).
    createMindStoneCompactionExtension(options.compaction),
    createMindStoneCompactionSafeguardExtension(options.compaction),
  ].filter((factory): factory is MindStonePiExtensionFactory => Boolean(factory));
}

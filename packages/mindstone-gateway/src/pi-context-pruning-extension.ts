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

/**
 * What the sliding window did to one model call (#510): the messages it was given and the messages it sent, and its
 * own estimate of the request before and after the cut (system prompt, tool schemas, messages and the reply's
 * reservation, with the margin; #519).
 */
export type MindStoneWindowCutReport = {
  messagesBefore: number;
  messagesAfter: number;
  usedBefore: number;
  usedAfter: number;
  contextWindowTokens: number;
  ceilingPercent: number;
  floorPercent: number;
  minRecentMessages: number;
};

export type MindStonePiFileOperations = {
  read?: Iterable<string>;
  edited?: Iterable<string>;
  written?: Iterable<string>;
};

export type MindStonePiCompactionPreparation = {
  messagesToSummarize?: MindStonePiContextMessage[];
  turnPrefixMessages?: MindStonePiContextMessage[];
  /** The cut falls inside a turn: Pi summarizes the turn's start (turnPrefixMessages) in a call of its own. */
  isSplitTurn?: boolean;
  firstKeptEntryId?: string;
  tokensBefore?: number;
  fileOps?: MindStonePiFileOperations;
  /** The summary of the compaction before this one: Pi's update prompt asks the model to keep all of it. */
  previousSummary?: string;
  settings?: { reserveTokens?: number; keepRecentTokens?: number };
};

/** An entry of the session's branch, as far as the compaction handlers read one. */
export type MindStonePiBranchEntry = {
  id?: string;
  type?: string;
  /** A message entry's message. */
  message?: MindStonePiContextMessage;
  summary?: unknown;
  /** A compaction entry's first kept entry: what the model is sent starts there. */
  firstKeptEntryId?: string;
  fromHook?: unknown;
  usage?: { output?: unknown };
  details?: { readFiles?: unknown; modifiedFiles?: unknown; mindstone?: unknown };
  /** A context edit's target, and its replacement (null: the target is left out of what the model is sent). */
  targetId?: string;
  replacement?: unknown;
};

export type MindStonePiSessionBeforeCompactEvent = {
  type: "session_before_compact";
  preparation?: MindStonePiCompactionPreparation;
  branchEntries?: MindStonePiBranchEntry[];
  customInstructions?: string;
  /** What started it: a manual compact (the gateway's own), the threshold, or overflow recovery. */
  reason?: "manual" | "threshold" | "overflow";
  /**
   * Whether Pi retries the turn's refused attempt after this compaction: true only on overflow recovery from an error or
   * a length stop (agent-session.ts, _checkCompaction). A cancel there ends the turn; anywhere else Pi goes on.
   */
  willRetry?: boolean;
  signal?: AbortSignal;
};

export type MindStonePiSessionBeforeCompactContext = {
  model?: unknown;
  modelRegistry?: {
    getApiKey?: (model: unknown) => Promise<unknown> | unknown;
  };
  sessionManager?: { getSessionId?(): string };
  /** The system prompt the model is sent. */
  getSystemPrompt?(): string;
};

export type MindStonePiCompactionSafeguardResult = {
  compaction: {
    summary: string;
    /** Null keeps nothing: Pi's appendCompaction points the cut at the compaction itself. */
    firstKeptEntryId?: string | null;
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
      // What the window left out, to the turn running in this session, for its transcript event (#510).
      const runtime = sessionKey ? compactionRuntimes.get(sessionKey) : undefined;
      try {
        runtime?.windowCut?.({
          messagesBefore: cut.messagesBefore,
          messagesAfter: cut.messagesAfter,
          usedBefore: cut.usedBefore,
          usedAfter: cut.usedAfter,
          contextWindowTokens: contextWindow,
          ceilingPercent: policy.ceilingPercent,
          floorPercent: policy.floorPercent,
          minRecentMessages: policy.minRecentMessages,
        });
      } catch {
        // Reporting never changes what is sent.
      }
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
          // mindstoneSafeguard: older messages were left out with no summary (#510 reads it for the transcript event).
          details: { readFiles, modifiedFiles, mindstoneSafeguard: true },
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
  /**
   * Why the fallback was used: the summary failed, a part of it was over its budget, or (written by the gateway after a
   * turn that ended with its window-full note) the model's window was full.
   */
  cause?: "summary_failed" | "over_budget" | "window_full";
  /** Pi wrote a history (it does only when a split turn has something earlier to summarize). */
  historyCall?: boolean;
  /** The condense ask ran and the history didn't shrink: within its budget, the summary is kept. */
  notShrunk?: { before: number; after: number };
  /** The summary's token ratio was outside SUMMARY_RATIO_RANGE: its raw value and the one used. */
  ratioClamped?: { raw: number; used: number };
  /** Written between turns (no turn in progress): whole turns were kept or left out. */
  betweenTurns?: boolean;
  previousHistoryTokens: number;
  historyTokens?: number;
  turnPrefixTokens?: number;
  historyBudget: number;
  turnPrefixBudget: number;
  /** What the fallback left out, by kind: counts only. */
  leftOut?: { messages: number; user: number; assistant: number; toolResults: number; other: number; currentTurn: number };
  /** The entries of the turn in progress the fallback left out (ids only): each tool call with its results. */
  omittedEntryIds?: string[];
  /** The fallback kept the turn's request but not even its latest tool exchange: they didn't fit the room together. */
  latestExchangeOmitted?: boolean;
  /** The turn's own request, kept whole, is over the model's window with the system prompt: the turn can't be answered. */
  requestTooLarge?: { tokens: number; window: number };
  /** Between turns, what Pi's cut kept was over the window by itself (an earlier turn too big to send): it was left out. */
  oversizedTurnLeftOut?: { tokens: number; window: number; messages: number };
  /**
   * Between turns, not even the newest whole turn fit the room: nothing was kept (firstKeptEntryId null), so the model
   * is never sent a reply or a tool call without the request it answered.
   */
  keptNothing?: boolean;
  /**
   * The gateway's compaction after a window-full note (cause "window_full"): the turns it set aside, the prompt tokens
   * it was sized from (the provider's count when `measured`, else characters / 4 with the request's overhead), the
   * window and the room it kept, in the same tokens.
   */
  windowFull?: MindStoneWindowFullRecord;
};

/**
 * What a gateway compaction set aside, in the shape the next turn's sentence reads (#642; piSetAsideSentence):
 * - `turns`: whole turns (their request among what was set aside); `partialTurns`: turns set aside in part (their
 *   request kept, or already left out), and `partialTurn` whether there is one;
 * - `earliest`: they are the conversation's first turns (no request before them, and no turn set aside in part);
 * - `lastRequestSetAside`: the newest request is among them; `ownTurnOnly`: nothing sent came before it.
 */
export type MindStoneSetAsideRecord = {
  turns: number;
  partialTurn: boolean;
  partialTurns?: number;
  earliest: boolean;
  lastRequestSetAside: boolean;
  ownTurnOnly: boolean;
};

/**
 * What the gateway's window-full compaction set aside (#642), counted only in what it set aside itself (never what an
 * earlier compaction or a context edit had already left out):
 * - `turns`: whole turns (their request among what was set aside); `partialTurn`: it also set aside the rest of a turn
 *   whose request an earlier compaction or edit had already left out;
 * - `earliest`: they are the conversation's first turns (no request before them, and no turn set aside in part);
 * - `lastRequestSetAside`: the newest request is among them, so it wasn't answered;
 * - `ownTurnOnly`: the newest turn was the only one the model was sent, so its own work filled the window;
 * - the prompt tokens it was sized from (the provider's count when `measured`, else characters / 4 with the overhead),
 *   the window and the room it kept, in the same tokens.
 */
export type MindStoneWindowFullRecord = {
  /** No count for this turn's last request: `promptTokens` is a floor (the request reached at least the window). */
  floor?: boolean;
  turns: number;
  partialTurn: boolean;
  earliest: boolean;
  lastRequestSetAside: boolean;
  ownTurnOnly: boolean;
  promptTokens: number;
  measured: boolean;
  window: number;
  room: number;
};

/** Pi's CompactionResult (vendor/pi/packages/coding-agent/src/core/compaction/compaction.ts), as far as it is read here. */
export type MindStonePiCompactionResult = {
  summary: string;
  firstKeptEntryId?: string;
  tokensBefore?: number;
  usage?: { output?: unknown };
  details?: { readFiles?: unknown; modifiedFiles?: unknown };
  /** The provider's output tokens for each summary call, measured on the call itself (Pi adds the two together). */
  callOutputs?: { history?: number; turnPrefix?: number };
};

/**
 * What a compaction needs from the session it runs in (#642). `summarize` is Pi's own `compact()`, given the session's
 * stream function (so the gateway's guards on every model call apply to it), the session's auth, thinking level, retry
 * settings and retry callbacks, as Pi's default compaction is; it also reports each summary call's own output tokens.
 * `omit` leaves session entries out of what the model is sent (Pi's context edits). `noteFailure` hands the failed
 * summary's message to the gateway's log line, in memory only: a provider's words are never written into the session.
 * Bound by the executor once the session exists, for as long as it runs.
 */
export type MindStoneCompactionRuntime = {
  summarize(input: { model: unknown; preparation: MindStonePiCompactionPreparation; customInstructions?: string; signal?: AbortSignal; reason?: string }): Promise<MindStonePiCompactionResult>;
  omit?(entryIds: string[]): void;
  /** Whether a turn's run has started: before it (Pi's check before a prompt, the gateway's own compact) none is. */
  turnInProgress?(): boolean;
  noteFailure?(message: string): void;
  /**
   * The turn's own request is over the model's window by itself and the summary failed (#642): nothing was compacted,
   * and the turn is answered with the too-long note. `reason` is what started the compaction, for the log line.
   */
  requestTooLarge?(size: { tokens: number; window: number }, reason?: string): void;
  /** The sliding window left messages out of one of this session's model calls (#510). */
  windowCut?(report: MindStoneWindowCutReport): void;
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
/** What Pi keeps after a cut when no setting gives it (settings-manager.ts). */
const PI_DEFAULT_KEEP_RECENT_TOKENS = 20_000;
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

/**
 * What a summary call wrote, as the provider counted it (#642): its output less the reasoning the provider counted in
 * it (Pi's Usage: reasoning is a subset of output), never below 0. Undefined without a count.
 */
export function summaryWrittenTokens(usage: { output?: unknown; reasoning?: unknown } | undefined): number | undefined {
  const output = usage?.output;
  if (typeof output !== "number" || !Number.isFinite(output)) return undefined;
  const reasoning = typeof usage?.reasoning === "number" && Number.isFinite(usage.reasoning) ? usage.reasoning : 0;
  return Math.max(0, output - reasoning);
}

/**
 * The range a summary's token ratio (its written tokens over its characters / 4) is held to (#642): a ratio outside it
 * is more likely a provider's miscount than the text's, so the nearest end is used and the gateway logs the raw value.
 */
export const SUMMARY_RATIO_RANGE = { min: 1, max: 2.5 } as const;

type SummaryRatio = { raw: number; used: number };

/**
 * A summary's ratio: what it wrote over its characters / 4. With no history call (a split turn with nothing earlier to
 * summarize), Pi's usage counts only the turn prefix it wrote, and the history is the previous summary's text, so only
 * the turn prefix's characters are measured.
 */
function providerRatio(usage: { output?: unknown; reasoning?: unknown } | undefined, summary: unknown, prefixOnly = false): SummaryRatio | undefined {
  const counted = summaryWrittenTokens(usage) ?? 0;
  const parts = summaryParts(typeof summary === "string" ? summary : "");
  const chars = prefixOnly ? parts.turnPrefix.length : parts.history.length + parts.turnPrefix.length;
  if (!(counted > 0) || !(chars > 0)) return undefined;
  const raw = counted / (chars / 4);
  return { raw, used: Math.min(SUMMARY_RATIO_RANGE.max, Math.max(SUMMARY_RATIO_RANGE.min, raw)) };
}

/** The session's ratio: from the newest compaction that recorded the provider's count of its summary. */
export function sessionSummaryRatio(branch: MindStonePiBranchEntry[] | undefined): SummaryRatio | undefined {
  for (const entry of [...(branch ?? [])].reverse()) {
    if (entry.type !== "compaction") continue;
    const prefixOnly = (entry.details?.mindstone as Partial<MindStoneCompactionRecord> | undefined)?.historyCall === false;
    const ratio = providerRatio(entry.usage as { output?: unknown; reasoning?: unknown } | undefined, entry.summary, prefixOnly);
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

function isMessageEntry(entry: MindStonePiBranchEntry | undefined, role: string): boolean {
  return entry?.type === "message" && entry.message?.role === role;
}

function countMessages(messages: Array<MindStonePiContextMessage | undefined>, into: NonNullable<MindStoneCompactionRecord["leftOut"]>): void {
  for (const message of messages) {
    if (!message) continue;
    into.messages += 1;
    if (message.role === "user") into.user += 1;
    else if (message.role === "assistant") into.assistant += 1;
    else if (message.role === "toolResult") into.toolResults += 1;
    else into.other += 1;
  }
}

/** A unit of the turn in progress: its request (a user message), or one tool exchange (a call with all its results). */
type TurnUnit = { request: boolean; ids: string[]; messages: MindStonePiContextMessage[]; tokens: number };

/**
 * The turn in progress, read from the session's branch: Pi's preparation names where its cut falls, not where the turn
 * starts, so the turn starts at the newest user message (as Pi finds a turn's start: compaction.ts,
 * findProjectedTurnStartIndex). Its units are its request and its tool exchanges: an assistant message with the tool
 * results that follow it, so a call and its results are never apart. Messages already left out by an earlier context
 * edit count nothing.
 */
function turnInProgress(branch: MindStonePiBranchEntry[]): { start: number; units: TurnUnit[] } | undefined {
  let start = -1;
  for (let index = branch.length - 1; index >= 0; index -= 1) if (isMessageEntry(branch[index], "user")) { start = index; break; }
  if (start < 0) return undefined;
  const leftOut = new Set(branch.filter((entry) => entry.type === "context_edit" && entry.replacement === null && entry.targetId).map((entry) => entry.targetId as string));
  const units: TurnUnit[] = [];
  let exchange: TurnUnit | undefined;
  for (let index = start; index < branch.length; index += 1) {
    const entry = branch[index]!;
    if (entry.type !== "message" || !entry.message || !entry.id || leftOut.has(entry.id)) continue;
    const tokens = estimateMessageTokens(entry.message);
    if (entry.message.role === "user") {
      exchange = undefined;
      units.push({ request: true, ids: [entry.id], messages: [entry.message], tokens });
    } else if (entry.message.role === "assistant") {
      exchange = { request: false, ids: [entry.id], messages: [entry.message], tokens };
      units.push(exchange);
    } else if (entry.message.role === "toolResult" && exchange) {
      exchange.ids.push(entry.id);
      exchange.messages.push(entry.message);
      exchange.tokens += tokens;
    }
  }
  return { start, units };
}

/** An entry's tokens as the model is sent it (characters / 4), nothing for one a context edit left out. */
function visibleTokens(branch: MindStonePiBranchEntry[], from: number): number {
  const leftOut = new Set(branch.filter((entry) => entry.type === "context_edit" && entry.replacement === null && entry.targetId).map((entry) => entry.targetId as string));
  return branch.slice(from).reduce((total, entry) => total + (entry.type === "message" && entry.message && entry.message.role !== "system" && !(entry.id && leftOut.has(entry.id)) ? estimateMessageTokens(entry.message) : 0), 0);
}

/**
 * Between turns (no turn in progress): where the newest whole turns that fit the room start, from no earlier than
 * `from`. It is always a request, so what is kept never starts on a reply, a tool call or a tool result without the
 * request they answer. Undefined when not even the newest whole turn fits: nothing is kept (the caller writes
 * firstKeptEntryId null), never the newest turn's answer without its question.
 */
function wholeTurnsCut(branch: MindStonePiBranchEntry[], from: number, room: number): number | undefined {
  let keepFrom: number | undefined;
  for (let index = branch.length - 1; index >= Math.max(0, from); index -= 1) {
    if (!isMessageEntry(branch[index], "user")) continue;
    if (visibleTokens(branch, index) > room) break;
    keepFrom = index;
  }
  return keepFrom;
}

/**
 * Where the fallback cuts (#642). The turn in progress keeps its request whole, always: a model must never answer a
 * turn without the question it was asked. Then its newest tool exchanges are kept while they fit the room, and the
 * older ones are left out, oldest first, each call with all its results. Earlier turns are left out first: one is kept
 * only when the whole turn in progress fits with room to spare. The room is what Pi keeps after a cut
 * (keepRecentTokens), at most what the window leaves beside the system prompt, the tools and the summary.
 */
function fallbackCut(
  preparation: MindStonePiCompactionPreparation,
  branch: MindStonePiBranchEntry[],
  live: boolean,
  room: number,
): { firstKeptEntryId: string | null; omitted: TurnUnit[]; olderLeftOut: MindStonePiContextMessage[]; latestExchangeOmitted: boolean } | undefined {
  const turn = turnInProgress(branch);
  const cutAt = branch.findIndex((entry) => entry.id === preparation.firstKeptEntryId);
  if (!turn || cutAt < 0) return undefined;
  if (!live) {
    // No turn is in progress: the newest turn is a finished one, and turns are kept or left out whole. When not even
    // the newest fits, nothing is kept (null), as the window-full compaction does: no answer without its question.
    const keepFrom = wholeTurnsCut(branch, cutAt, room);
    const olderLeftOut = branch.slice(cutAt, keepFrom ?? branch.length).flatMap((entry) => (entry.type === "message" && entry.message && entry.message.role !== "system" ? [entry.message] : []));
    return { firstKeptEntryId: keepFrom === undefined ? null : (branch[keepFrom]!.id as string), omitted: [], olderLeftOut, latestExchangeOmitted: false };
  }
  let used = turn.units.filter((unit) => unit.request).reduce((total, unit) => total + unit.tokens, 0);
  let stopped = false;
  const omitted: TurnUnit[] = [];
  for (const unit of [...turn.units].reverse()) {
    // The request stays whole, whatever its size.
    if (unit.request) continue;
    if (!stopped && used + unit.tokens <= room) {
      used += unit.tokens;
      continue;
    }
    stopped = true;
    omitted.push(unit);
  }
  const newest = [...turn.units].reverse().find((unit) => !unit.request);
  // Earlier turns: only where Pi's cut kept some, and only while the whole turn in progress was kept.
  let keepFrom = turn.start;
  const piKeptFrom = Math.min(cutAt, turn.start);
  if (omitted.length === 0) {
    for (let index = turn.start - 1; index >= piKeptFrom; index -= 1) {
      if (!isMessageEntry(branch[index], "user")) continue;
      const tokens = branch.slice(index, keepFrom).reduce((total, entry) => total + (entry.type === "message" && entry.message ? estimateMessageTokens(entry.message) : 0), 0);
      if (used + tokens > room) break;
      used += tokens;
      keepFrom = index;
    }
  }
  const olderLeftOut = branch.slice(piKeptFrom, keepFrom).flatMap((entry) => (entry.type === "message" && entry.message && entry.message.role !== "system" ? [entry.message] : []));
  return {
    firstKeptEntryId: branch[keepFrom]!.id as string,
    omitted,
    olderLeftOut,
    latestExchangeOmitted: Boolean(newest && omitted.includes(newest)),
  };
}

function keepRecentRoom(preparation: MindStonePiCompactionPreparation): number {
  return typeof preparation.settings?.keepRecentTokens === "number" && preparation.settings.keepRecentTokens > 0 ? preparation.settings.keepRecentTokens : PI_DEFAULT_KEEP_RECENT_TOKENS;
}

function systemTokens(ctx: MindStonePiSessionBeforeCompactContext): number {
  try {
    return Math.ceil((ctx.getSystemPrompt?.() ?? "").length / 4);
  } catch {
    return 0;
  }
}

/** What a request carries besides its messages: the system prompt, the tool schemas and the summary it starts with. */
type RequestOverhead = { system: number; tools: number; summary: number };

/** Characters the fallback's note line adds to the summary it writes (fallbackNote: about 200 at most). */
const FALLBACK_NOTE_CHARS = 200;

/** The summary the fallback writes, in characters / 4: the previous summary unchanged plus its note line (#642). */
function fallbackSummaryTokens(previousSummary: string | undefined): number {
  return Math.ceil(((previousSummary?.length ?? 0) + FALLBACK_NOTE_CHARS) / 4);
}

/**
 * The room the fallback keeps (#642): Pi's keepRecentTokens, at most what the window leaves (less Pi's 4,096 and the
 * request's overhead, at the session's ratio), never below 0.
 */
function fallbackRoom(preparation: MindStonePiCompactionPreparation, window: number, ratio: number, overhead: RequestOverhead): number {
  const keep = keepRecentRoom(preparation);
  if (!(window > 0)) return keep;
  const fits = Math.floor((window - PI_CONTEXT_SAFETY_TOKENS) / ratio) - overhead.system - overhead.tools - overhead.summary;
  return Math.max(0, Math.min(keep, fits));
}

/**
 * The turn's own request against the model's window (#642): kept whole, a request that is itself over the window with
 * the system prompt, the tool schemas and the summary can't be answered however much else is left out. Tokens are
 * characters / 4 at the session's ratio.
 */
function requestOverWindow(
  branch: MindStonePiBranchEntry[],
  firstKeptEntryId: string | undefined,
  window: number,
  ratio: number,
  overhead: RequestOverhead,
  live: boolean,
): MindStoneCompactionRecord["requestTooLarge"] {
  if (!live || !(window > 0)) return undefined;
  const turn = turnInProgress(branch);
  if (!turn) return undefined;
  // Only a request the model is sent whole: one a cut inside the turn left in Pi's summary is not.
  const cutAt = branch.findIndex((entry) => entry.id === firstKeptEntryId);
  if (cutAt > turn.start) return undefined;
  const request = turn.units.filter((unit) => unit.request).reduce((total, unit) => total + unit.tokens, 0);
  const tokens = Math.ceil((request + overhead.system + overhead.tools + overhead.summary) * ratio);
  return tokens + PI_CONTEXT_SAFETY_TOKENS > window ? { tokens, window } : undefined;
}

const FALLBACK_CAUSE_TEXT: Record<NonNullable<MindStoneCompactionRecord["cause"]>, string> = {
  summary_failed: "the summary could not be written",
  over_budget: "the summary was longer than its room",
  window_full: "the model's window was full",
};

/** The request's overhead in characters / 4: the system prompt and the tool schemas, as the model is sent them. */
export function requestOverheadTokens(systemPrompt: string | undefined, tools: Array<{ name: string; description?: string; parameters?: unknown }>): { system: number; tools: number } {
  const system = Math.ceil((systemPrompt ?? "").length / 4);
  if (tools.length === 0) return { system, tools: 0 };
  return { system, tools: Math.ceil(JSON.stringify(tools.map((tool) => ({ name: tool.name, description: tool.description ?? "", parameters: tool.parameters ?? {} }))).length / 4) };
}

/** Pi's tools that change a file (their paths are Pi's modified files). */
const PI_CHANGING_TOOLS = ["write", "edit"];

/** The files a left-out message read or changed, as Pi lists them (its read, write and edit tools' paths). */
function addFileOperations(message: MindStonePiContextMessage, read: Set<string>, modified: Set<string>): void {
  if (message.role !== "assistant" || !Array.isArray(message.content)) return;
  for (const part of message.content as Array<{ type?: unknown; name?: unknown; arguments?: { path?: unknown } }>) {
    if (part?.type !== "toolCall" || typeof part.arguments?.path !== "string") continue;
    if (part.name === "read") read.add(part.arguments.path);
    else if (PI_CHANGING_TOOLS.includes(String(part.name))) modified.add(part.arguments.path);
  }
}

/** Why the gateway wrote no compaction after a window-full note. */
export type MindStoneWindowFullSkip =
  /** The newest compaction is already the gateway's after a note, and no turn came after it (one per note). */
  | "already_compacted"
  /** The agent's instructions and tool schemas alone are over the model's window: no cut can make room. */
  | "overhead_over_window"
  /** Every turn already fits the room: there is nothing to set aside. */
  | "nothing_to_leave_out";

/**
 * The gateway's compaction after a turn that ended with its window-full note (#642): the turn's last call stopped at
 * the model's window with nothing written, and Pi may find no cut of its own (it cuts by characters / 4, which can be
 * far below the provider's count), so every later turn would stop there too. Written with no model call, as the
 * fallback is: the previous summary unchanged plus one line of counts, and the earlier compaction's file lists carried.
 *
 * Sized from the provider's count of the turn's last request (`promptTokens`, input plus cache reads) over that
 * request's characters / 4 with its overhead, never below 1; with no count it is characters / 4 with the overhead. It
 * cuts at whole turns (wholeTurnsCut, so a tool call keeps its results) and keeps the newest turns that fit in half of
 * what the window leaves beside the system prompt, the tool schemas and the summary.
 *
 * It returns the entry to append (Pi's appendCompaction, which only appends), or why there is none. One per note: a
 * second note with no user turn since the gateway's last one writes nothing.
 */
export function windowFullCompaction(input: {
  branch: MindStonePiBranchEntry[];
  window: number;
  promptTokens?: number;
  overhead: { system: number; tools: number };
}): { compaction: { summary: string; firstKeptEntryId: string | null; tokensBefore: number; details: { readFiles: string[]; modifiedFiles: string[]; mindstone: MindStoneCompactionRecord } } } | { skipped: MindStoneWindowFullSkip; overheadTokens: number; promptTokens: number; reserveTokens: number } {
  const { branch, window, overhead } = input;
  let latest = -1;
  for (let index = branch.length - 1; index >= 0; index -= 1) if (branch[index]?.type === "compaction") { latest = index; break; }
  const previousEntry = latest >= 0 ? branch[latest] : undefined;
  const previousRecord = previousEntry?.details?.mindstone as Partial<MindStoneCompactionRecord> | undefined;
  const userSince = branch.slice(latest + 1).some((entry) => isMessageEntry(entry, "user"));
  const previousSummary = typeof previousEntry?.summary === "string" ? previousEntry.summary : undefined;
  const summaryChars = (previousSummary?.length ?? 0) + FALLBACK_NOTE_CHARS;
  const keptStart = previousEntry ? Math.max(0, branch.findIndex((entry) => entry.id === previousEntry.firstKeptEntryId)) : 0;
  const base = overhead.system + overhead.tools + Math.ceil(summaryChars / 4);
  const estimate = base + visibleTokens(branch, keptStart);
  // The provider's counts over characters / 4: of this turn's last request when it reported one, and of the calls in
  // what the model is sent (each was sent what came before it; a refused call or one with no usage has none), at most
  // the newest 20. The room is sized at the highest (so what is kept fits), and the instructions and tools are called
  // over the window only at the lowest (a provider's count of one overflowing request can run high).
  // A count over the window (a silent overflow's) sizes the room but never the overhead: it is no measure of a request
  // the model could take.
  const turnCount = typeof input.promptTokens === "number" && Number.isFinite(input.promptTokens) && input.promptTokens > 0 ? input.promptTokens : 0;
  const ratios: number[] = [];
  const withinWindow: number[] = [];
  const add = (counted: number, sentEstimate: number): void => {
    const value = counted / Math.max(1, sentEstimate);
    ratios.push(value);
    if (!(window > 0) || counted <= window) withinWindow.push(value);
  };
  if (turnCount > 0) add(turnCount, estimate);
  // Only calls after the latest compaction: those were sent its summary, the kept part from keptStart and what came
  // after, which is what the estimate counts (a call before it was sent the context from before the compaction).
  for (let index = branch.length - 1; index > latest && index >= keptStart && ratios.length < 20; index -= 1) {
    const usage = branch[index]?.type === "message" && branch[index]?.message?.role === "assistant" ? (branch[index]!.message as { usage?: { input?: unknown; cacheRead?: unknown } }).usage : undefined;
    const counted = (typeof usage?.input === "number" ? usage.input : 0) + (typeof usage?.cacheRead === "number" ? usage.cacheRead : 0);
    if (counted > 0) add(counted, base + visibleTokens(branch.slice(0, index), keptStart));
  }
  const measured = ratios.length > 0;
  const overheadTokens = Math.ceil((overhead.system + overhead.tools) * (withinWindow.length > 0 ? Math.max(1, Math.min(...withinWindow)) : 1));
  // With no count for this turn's last request (a refusal, or no usage), the window-full turn itself shows that request
  // reached the window: the room is sized as if it counted at least the window (never from characters / 4 alone).
  const reached = turnCount === 0 && window > 0 ? [window / Math.max(1, estimate)] : [];
  const ratio = Math.max(1, ...ratios, ...reached);
  const promptTokens = turnCount > 0 ? turnCount : Math.ceil(estimate * ratio);
  if (previousRecord?.cause === "window_full" && !userSince) return { skipped: "already_compacted", overheadTokens, promptTokens, reserveTokens: PI_CONTEXT_SAFETY_TOKENS };
  // Pi keeps 4,096 of the window for the reply (PI_CONTEXT_SAFETY_TOKENS): instructions and tools at or over the rest
  // leave no room however much is set aside.
  if (!(window > 0) || overheadTokens + PI_CONTEXT_SAFETY_TOKENS >= window) return { skipped: "overhead_over_window", overheadTokens, promptTokens, reserveTokens: PI_CONTEXT_SAFETY_TOKENS };
  const room = Math.max(0, Math.floor(((window - PI_CONTEXT_SAFETY_TOKENS) / ratio - overhead.system - overhead.tools - Math.ceil(summaryChars / 4)) / 2));
  const omittedByEdit = new Set(branch.filter((entry) => entry.type === "context_edit" && entry.replacement === null && entry.targetId).map((entry) => entry.targetId as string));
  const sent = (entry: MindStonePiBranchEntry | undefined): boolean => entry?.type === "message" && Boolean(entry.message) && entry.message?.role !== "system" && !(entry.id && omittedByEdit.has(entry.id));
  const keepFrom = wholeTurnsCut(branch, keptStart, room) ?? branch.length;
  // When not even the newest turn fits, nothing is kept: no answer is sent without its question.
  const nothingFits = !branch.slice(keepFrom).some((entry) => isMessageEntry(entry, "user") && sent(entry));
  const setAsideEnd = nothingFits ? branch.length : keepFrom;
  const setAside = branch.slice(keptStart, setAsideEnd).map((entry, offset) => ({ entry, index: keptStart + offset })).filter(({ entry }) => sent(entry));
  if (setAside.length === 0 || (!nothingFits && !branch[keepFrom]?.id)) return { skipped: "nothing_to_leave_out", overheadTokens, promptTokens, reserveTokens: PI_CONTEXT_SAFETY_TOKENS };
  const leftOutMessages = setAside.map(({ entry }) => entry.message as MindStonePiContextMessage);
  const leftOut = { messages: 0, user: 0, assistant: 0, toolResults: 0, other: 0, currentTurn: 0 };
  countMessages(leftOutMessages, leftOut);
  const firstSetAside = setAside[0]!;
  const partialTurn = firstSetAside.entry.message?.role !== "user";
  const requestsBefore = branch.slice(0, firstSetAside.index).some((entry) => isMessageEntry(entry, "user"));
  let newestRequest = -1;
  for (let index = branch.length - 1; index >= 0; index -= 1) if (isMessageEntry(branch[index], "user") && sent(branch[index])) { newestRequest = index; break; }
  const lastRequestSetAside = setAside.some(({ index }) => index === newestRequest);
  // A newest request before the latest compaction's first kept entry isn't kept verbatim either (Pi's own recovery
  // summarized it): it counts as set aside, so the note says to send it again.
  const requestSetAside = lastRequestSetAside || (newestRequest >= 0 && newestRequest < keptStart);
  // Nothing the model was sent came before the newest request: that turn's own work filled the window.
  const ownTurnOnly = newestRequest >= keptStart && !branch.slice(keptStart, newestRequest).some((entry) => sent(entry));
  const read = new Set<string>();
  const modified = new Set<string>();
  for (const file of Array.isArray(previousEntry?.details?.readFiles) ? previousEntry.details.readFiles : []) if (typeof file === "string") read.add(file);
  for (const file of Array.isArray(previousEntry?.details?.modifiedFiles) ? previousEntry.details.modifiedFiles : []) if (typeof file === "string") modified.add(file);
  for (const message of leftOutMessages) addFileOperations(message, read, modified);
  const { readFiles, modifiedFiles } = computeFileLists({ read, edited: modified, written: new Set() });
  const note = fallbackNote("window_full", leftOut);
  return {
    compaction: {
      summary: previousSummary ? `${previousSummary}\n\n${note}` : note,
      // Nothing fits: null keeps nothing (Pi's appendCompaction then points the cut at the compaction itself).
      firstKeptEntryId: nothingFits ? null : String(branch[keepFrom]!.id),
      tokensBefore: promptTokens,
      details: {
        readFiles,
        modifiedFiles,
        mindstone: {
          path: "fallback",
          cause: "window_full",
          condensed: false,
          betweenTurns: true,
          previousHistoryTokens: 0,
          historyBudget: 0,
          turnPrefixBudget: 0,
          leftOut,
          windowFull: { floor: turnCount === 0, turns: leftOut.user, partialTurn, earliest: !partialTurn && !requestsBefore && !requestSetAside, lastRequestSetAside: requestSetAside, ownTurnOnly, promptTokens, measured, window, room: Math.floor(room * ratio) },
        },
      },
    },
  };
}

/** Whether a compaction is the gateway's (#642): written with no model call (path "fallback": the window-full compaction
 * after a note, or the fallback for a failed or over-budget summary) and leaving messages out. Pi's summaries are not. */
function isGatewayCompaction(entry: MindStonePiBranchEntry | undefined): boolean {
  const record = entry?.details?.mindstone as Partial<MindStoneCompactionRecord> | undefined;
  return entry?.type === "compaction" && record?.path === "fallback" && (record.leftOut?.messages ?? 0) > 0;
}

/**
 * What the gateway's compaction at `at` set aside (#642), read from the branch: the messages the model was sent just
 * before it (from the latest earlier compaction's first kept entry, less what a context edit had left out; the edits this
 * compaction made itself are its own) that it no longer is after it. `before` is what was sent before it.
 */
function setAsideBy(branch: MindStonePiBranchEntry[], at: number): { gone: number[]; before: number[] } {
  const compaction = branch[at]!;
  let previous = -1;
  for (let index = at - 1; index >= 0; index -= 1) if (branch[index]?.type === "compaction") { previous = index; break; }
  const keptStart = (index: number): number => {
    const kept = branch[index]!.firstKeptEntryId;
    if (kept === null || kept === undefined) return index + 1;
    const found = branch.findIndex((entry) => entry.id === kept);
    return found >= 0 ? found : index + 1;
  };
  const from = previous >= 0 ? keptStart(previous) : 0;
  const own = new Set(((compaction.details?.mindstone as Partial<MindStoneCompactionRecord> | undefined)?.omittedEntryIds ?? []));
  const edited = new Set(branch.slice(0, at).filter((entry) => entry.type === "context_edit" && entry.replacement === null && entry.targetId).map((entry) => entry.targetId as string));
  const sent = (index: number, edits: (id: string) => boolean): boolean => {
    const entry = branch[index];
    return entry?.type === "message" && Boolean(entry.message) && entry.message?.role !== "system" && !(entry.id && edits(entry.id));
  };
  const before: number[] = [];
  for (let index = from; index < at; index += 1) if (sent(index, (id) => edited.has(id) && !own.has(id))) before.push(index);
  const keptFrom = keptStart(at);
  const gone = before.filter((index) => !(index >= keptFrom && sent(index, (id) => edited.has(id))));
  return { gone, before };
}

/** An assistant message that answered its turn: it stopped on its own ("stop") with text. */
function answeredEntry(entry: MindStonePiBranchEntry | undefined): boolean {
  if (!isMessageEntry(entry, "assistant") || entry?.message?.stopReason !== "stop") return false;
  const content = entry?.message?.content;
  return Array.isArray(content) && (content as Array<{ type?: string; text?: unknown }>).some((part) => part?.type === "text" && typeof part.text === "string" && part.text.trim() !== "");
}

/**
 * What the gateway's compactions in `range` (by default: since the newest user turn) set aside, together, for the
 * sentence the next turn opens with (#642): every message any of them left out of what the model is sent, each in its
 * turn (from the request at or before it): a turn counts whole when its request is among them, in part otherwise. The
 * newest request counts when it is among them, or when a window-full compaction among them found it before the latest
 * compaction's first kept entry (Pi's own recovery summarized it). Undefined when there is none.
 */
export function gatewaySetAside(branch: MindStonePiBranchEntry[], range?: { from: number; to: number }): MindStoneSetAsideRecord | undefined {
  let newestUser = -1;
  for (let index = branch.length - 1; index >= 0; index -= 1) if (isMessageEntry(branch[index], "user")) { newestUser = index; break; }
  const from = range?.from ?? newestUser + 1;
  const to = Math.min(branch.length, range?.to ?? branch.length);
  const compactions: number[] = [];
  for (let index = Math.max(0, from); index < to; index += 1) if (isGatewayCompaction(branch[index])) compactions.push(index);
  if (compactions.length === 0) return undefined;
  const first = compactions[0]!;
  const edited = new Set(branch.slice(0, first).filter((entry) => entry.type === "context_edit" && entry.replacement === null && entry.targetId).map((entry) => entry.targetId as string));
  let newestRequest = -1;
  for (let index = first - 1; index >= 0; index -= 1) if (isMessageEntry(branch[index], "user") && !(branch[index]!.id && edited.has(branch[index]!.id as string))) { newestRequest = index; break; }
  const gone = new Set<number>();
  let summarized = false;
  let sentBeforeRequest = false;
  // The window-full note's own verdict on whether the turn's own work filled the window, when it set the request aside.
  let noteOwnTurn: boolean | undefined;
  for (const at of compactions) {
    const by = setAsideBy(branch, at);
    for (const index of by.gone) gone.add(index);
    if (by.before.some((index) => index < newestRequest)) sentBeforeRequest = true;
    const record = branch[at]!.details?.mindstone as Partial<MindStoneCompactionRecord> | undefined;
    if (record?.cause !== "window_full") continue;
    if (by.gone.includes(newestRequest)) noteOwnTurn = record.windowFull?.ownTurnOnly === true;
    else if (record.windowFull?.lastRequestSetAside === true) summarized = true;
  }
  if (gone.size === 0) {
    // Its messages can't be placed in the branch: the count alone, never silent.
    const users = compactions.reduce((total, at) => total + ((branch[at]!.details?.mindstone as Partial<MindStoneCompactionRecord> | undefined)?.leftOut?.user ?? 0), 0);
    return { turns: users, partialTurn: users === 0, earliest: false, lastRequestSetAside: false, ownTurnOnly: false };
  }
  const out = [...gone].sort((a, b) => a - b);
  const turnStart = (index: number): number => {
    for (let at = index; at >= 0; at -= 1) if (isMessageEntry(branch[at], "user")) return at;
    return -1;
  };
  const turnsOut = new Map<number, boolean>();
  for (const index of out) {
    const start = turnStart(index);
    turnsOut.set(start, turnsOut.get(start) === true || index === start);
  }
  const turns = [...turnsOut.values()].filter(Boolean).length;
  const partialTurns = turnsOut.size - turns;
  // Whether that request was answered is what the session records after it, before the first of these compactions: an
  // assistant message that stopped on its own ("stop") with text. A turn that ended with a window-full note or the
  // too-long note has none (its last call stopped at "length" or failed; the note is the reply, not an entry), nor does
  // a provider that wrote nothing. An answered request that is set aside gets no clause about the previous message.
  // Read up to the next request (or the range's end), not only up to the first compaction: a turn answered after a
  // compaction written during it (a mid-run fallback, which keeps the request) was still answered.
  let answerEnd = to;
  for (let index = newestRequest + 1; index < to; index += 1) if (isMessageEntry(branch[index], "user")) { answerEnd = index; break; }
  const answered = newestRequest >= 0 && branch.slice(newestRequest + 1, answerEnd).some(answeredEntry);
  const requestOut = newestRequest >= 0 && gone.has(newestRequest) && !answered;
  const lastRequestSetAside = requestOut || summarized;
  return {
    turns,
    partialTurn: partialTurns > 0,
    ...(partialTurns > 1 ? { partialTurns } : {}),
    earliest: partialTurns === 0 && !branch.slice(0, out[0]).some((entry) => isMessageEntry(entry, "user")) && !lastRequestSetAside,
    lastRequestSetAside,
    // That turn's own work filled the window: as its note found it, else nothing sent came before its request.
    ownTurnOnly: requestOut && (noteOwnTurn ?? !sentBeforeRequest),
  };
}

/**
 * What a turn's reply opens with (#642): every gateway compaction from just after the previous user turn up to this
 * turn's request (`before` is the branch's length before the turn; its request is the first user message from there),
 * read together by gatewaySetAside, so one reply says one sentence, and a turn two of them set aside in part (one at the
 * end of the previous turn, one by Pi's check before this prompt) is counted once. Undefined when there is none.
 */
export function turnSetAside(branch: MindStonePiBranchEntry[], before: number): MindStoneSetAsideRecord | undefined {
  const end = Math.min(Math.max(0, before), branch.length);
  let priorUser = -1;
  for (let index = end - 1; index >= 0; index -= 1) if (isMessageEntry(branch[index], "user")) { priorUser = index; break; }
  const requestAt = branch.findIndex((entry, index) => index >= end && isMessageEntry(entry, "user"));
  return gatewaySetAside(branch, { from: priorUser + 1, to: requestAt > end ? requestAt : end });
}

/** The fallback's line: what was left out, in counts and kinds, never their content. */
export function fallbackNote(cause: NonNullable<MindStoneCompactionRecord["cause"]>, leftOut: NonNullable<MindStoneCompactionRecord["leftOut"]>): string {
  const kinds = [`${leftOut.user} from the user`, `${leftOut.assistant} from the assistant`, `${leftOut.toolResults} tool ${leftOut.toolResults === 1 ? "result" : "results"}`];
  if (leftOut.other > 0) kinds.push(`${leftOut.other} other`);
  const current = leftOut.currentTurn > 0 ? `, ${leftOut.currentTurn} of them from the turn in progress` : "";
  return `${FALLBACK_NOTE_PREFIX} (${FALLBACK_CAUSE_TEXT[cause]}): ${leftOut.messages} earlier ${leftOut.messages === 1 ? "message" : "messages"} (${kinds.join(", ")})${current}.]`;
}

/**
 * The compaction written with no model call (#642): the summary of the compaction before it, unchanged, and one line
 * naming what was left out. Nothing summarized earlier is lost; the turn in progress keeps its request whole and its
 * newest tool exchanges (fallbackCut); Pi then carries on or retries the turn.
 */
function fallbackCompaction(input: {
  preparation: MindStonePiCompactionPreparation;
  branch: MindStonePiBranchEntry[];
  record: MindStoneCompactionRecord;
  cause: NonNullable<MindStoneCompactionRecord["cause"]>;
  runtime: MindStoneCompactionRuntime;
  live: boolean;
  window: number;
  ratio: number;
  overhead: Omit<RequestOverhead, "summary">;
}): MindStonePiCompactionSafeguardResult {
  const { preparation, record, cause, live } = input;
  const previous = preparation.previousSummary;
  // The summary this compaction writes starts what is kept; its note line is short and counted with it.
  const summaryTokens = fallbackSummaryTokens(previous);
  const room = fallbackRoom(preparation, input.window, input.ratio, { ...input.overhead, summary: summaryTokens });
  const cut = fallbackCut(preparation, input.branch, live, room);
  const leftOut = { messages: 0, user: 0, assistant: 0, toolResults: 0, other: 0, currentTurn: 0 };
  countMessages(preparation.messagesToSummarize ?? [], leftOut);
  const omittedIds = cut ? cut.omitted.flatMap((unit) => unit.ids) : [];
  if (cut) {
    countMessages(cut.olderLeftOut, leftOut);
    const before = leftOut.messages;
    countMessages(cut.omitted.flatMap((unit) => unit.messages), leftOut);
    leftOut.currentTurn = leftOut.messages - before;
    if (omittedIds.length > 0) input.runtime.omit?.(omittedIds);
  } else {
    // No turn found in the branch: Pi's own cut, as it chose it.
    const before = leftOut.messages;
    countMessages(preparation.turnPrefixMessages ?? [], leftOut);
    leftOut.currentTurn = leftOut.messages - before;
  }
  const { readFiles, modifiedFiles } = computeFileLists(preparation.fileOps);
  const note = fallbackNote(cause, leftOut);
  const summary = previous ? `${previous}\n\n${note}` : note;
  // Between turns, not even the newest whole turn fit: nothing is kept (null; Pi's appendCompaction then points the cut at
  // the compaction itself).
  const keptNothing = !live && cut?.firstKeptEntryId === null;
  return {
    compaction: {
      summary,
      firstKeptEntryId: keptNothing ? null : cut?.firstKeptEntryId ?? preparation.firstKeptEntryId,
      tokensBefore: preparation.tokensBefore,
      details: {
        readFiles,
        modifiedFiles,
        mindstone: {
          ...record,
          path: "fallback",
          cause,
          leftOut,
          ...(live ? {} : { betweenTurns: true }),
          ...(keptNothing ? { keptNothing: true } : {}),
          ...(omittedIds.length > 0 ? { omittedEntryIds: omittedIds } : {}),
          ...(cut?.latestExchangeOmitted ? { latestExchangeOmitted: true } : {}),
        },
      },
    },
  };
}

/**
 * The measured check on a summary the model wrote (#642): it fails the attempt only when a part is over its own
 * budget. Each part is measured by its own call's written tokens, as the provider counted them (Pi makes the history
 * and the turn prefix two calls); a part whose call wasn't measured is measured at the provider's ratio for the
 * summary. Pi makes no history call when a split turn has nothing earlier to summarize (compaction.ts, compact():
 * the previous summary stands as the history), so the history is checked only when it was written. A condensed
 * history that didn't shrink is within its budget and kept; the record says so for the log.
 */
function checkSummary(
  result: MindStonePiCompactionResult,
  record: MindStoneCompactionRecord,
  previousHistoryChars: number,
  fallbackRatio: number,
  previousRecordTokens: number | undefined,
): NonNullable<MindStoneCompactionRecord["cause"]> | undefined {
  const parts = summaryParts(result.summary);
  const measured = providerRatio(result.usage, result.summary, record.historyCall === false);
  const ratio = measured?.used ?? fallbackRatio;
  if (measured && measured.used !== measured.raw && (result.callOutputs?.history === undefined || (parts.split && result.callOutputs?.turnPrefix === undefined))) record.ratioClamped = measured;
  record.historyTokens = record.historyCall
    ? result.callOutputs?.history ?? summaryTokens(parts.history.length, ratio)
    : previousRecordTokens ?? record.previousHistoryTokens;
  if (parts.split) record.turnPrefixTokens = result.callOutputs?.turnPrefix ?? summaryTokens(parts.turnPrefix.length, ratio);
  const overBudget = (record.historyCall && record.historyTokens > record.historyBudget) || (record.turnPrefixTokens ?? 0) > record.turnPrefixBudget;
  if (overBudget) return "over_budget";
  if (record.condensed && parts.history.length >= previousHistoryChars) record.notShrunk = { before: record.previousHistoryTokens, after: record.historyTokens };
  return undefined;
}

/** The previous summary's history in tokens: its own call's count when this handler recorded it, else at the ratio. */
function previousHistoryTokens(branch: MindStonePiBranchEntry[] | undefined, previous: string | undefined, chars: number, ratio: number): { tokens: number; recorded?: number } {
  const entry = [...(branch ?? [])].reverse().find((candidate) => candidate.type === "compaction");
  const record = entry && entry.summary === previous ? (entry.details?.mindstone as Partial<MindStoneCompactionRecord> | undefined) : undefined;
  if (record?.path === "model" && typeof record.historyTokens === "number" && record.historyTokens > 0) return { tokens: record.historyTokens, recorded: record.historyTokens };
  return { tokens: summaryTokens(chars, ratio) };
}

/**
 * The gateway's compaction handler (#642). It runs Pi's own compaction for every summary that reaches it (overflow
 * recovery, threshold compaction where it is on, the gateway's own compact), and:
 * - when a history is written and the earlier summary's history is over half its budget, asks for a condensed history
 *   (Pi's update prompt asks the model to keep all of the earlier summary, so without this it grows with each
 *   compaction until it can't be written within its budget, and every compaction after that fails);
 * - measures the summary it gets (checkSummary);
 * - when the summary fails or a part is over its budget, writes the compaction itself with no model call
 *   (fallbackCompaction), so a conversation never stays at a full window with nothing compacting it; but when the
 *   turn's own request is over the window by itself, it writes none and leaves nothing earlier out (see `failed`);
 * - records when the turn's own request, kept whole, is over the window (the gateway then answers the turn with that).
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
      const branch = event.branchEntries ?? [];
      const live = runtime.turnInProgress?.() !== false;
      carryEarlierFileLists(preparation, branch);
      const reserve = typeof preparation.settings?.reserveTokens === "number" && preparation.settings.reserveTokens > 0 ? preparation.settings.reserveTokens : PI_DEFAULT_RESERVE_TOKENS;
      const budgets = summaryBudgets(reserve, (ctx.model as { maxTokens?: number }).maxTokens);
      const sessionRatio = sessionSummaryRatio(branch);
      const ratio = sessionRatio?.used ?? 1;
      const window = (ctx.model as { contextWindow?: number }).contextWindow ?? 0;
      const overhead = { system: systemTokens(ctx), tools: toolSchemaTokens(api) };
      const previous = summaryParts(preparation.previousSummary);
      const previousTokens = previousHistoryTokens(branch, preparation.previousSummary, previous.history.length, ratio);
      // Pi skips the history call only for a split turn with nothing earlier to summarize: the previous summary then
      // stands as the history (compaction.ts, compact()). Every other compaction writes one.
      const splitWithPrefix = preparation.isSplitTurn === true && (preparation.turnPrefixMessages?.length ?? 0) > 0;
      const historyCall = !splitWithPrefix || (preparation.messagesToSummarize?.length ?? 0) > 0;
      const condensed = historyCall && previous.history.length > 0 && previousTokens.tokens > budgets.history / 2;
      const record: MindStoneCompactionRecord = { path: "model", historyCall, condensed, previousHistoryTokens: previousTokens.tokens, historyBudget: budgets.history, turnPrefixBudget: budgets.turnPrefix };
      if (sessionRatio && sessionRatio.used !== sessionRatio.raw) record.ratioClamped = sessionRatio;
      const failed = (cause: NonNullable<MindStoneCompactionRecord["cause"]>): MindStonePiSessionBeforeCompactResult | undefined => {
        // The turn's own request, kept whole, is over the window by itself (with the summary the fallback would send: the
        // previous one and its note): no cut can make room for it, so the fallback leaves nothing earlier out and writes
        // no compaction (the history stays as it was). Only on Pi's overflow recovery of a refused attempt (willRetry)
        // does the cancel end the turn: there the request, which can never be sent, is left out of what later turns send
        // with anything of its turn after it (no answer without its question; Pi has already left out the failed
        // attempt), by a context edit (the session keeps it), and the turn is answered with the too-long note. Anywhere
        // else (Pi's threshold between tool calls, or after an answered run) Pi goes on after the cancel or the turn was
        // answered: the request stays in view and nothing is noted; a refusal later comes back here as overflow.
        const tooLarge = requestOverWindow(branch, undefined, window, ratio, { ...overhead, summary: fallbackSummaryTokens(preparation.previousSummary) }, live);
        if (tooLarge) {
          if (event.reason === "overflow" && event.willRetry === true) {
            const request = turnInProgress(branch)?.units.flatMap((unit) => unit.ids) ?? [];
            if (request.length > 0) runtime.omit?.(request);
            runtime.requestTooLarge?.(tooLarge, event.reason);
          }
          return { cancel: true };
        }
        const written = fallbackCompaction({ preparation, branch, record, cause, runtime, live, window, ratio, overhead });
        return written;
      };
      const asks = [event.customInstructions, condensed ? condenseAsk(previousTokens.tokens, budgets.history) : undefined].filter((text): text is string => Boolean(text));
      let result: MindStonePiCompactionResult;
      try {
        result = await runtime.summarize({ model: ctx.model, preparation, customInstructions: asks.length > 0 ? asks.join("\n\n") : undefined, signal: event.signal, reason: event.reason });
      } catch (error) {
        // A stopped compaction stays stopped: Pi sees the abort and writes nothing.
        if (event.signal?.aborted) return undefined;
        runtime.noteFailure?.(error instanceof Error ? error.message : String(error));
        return failed("summary_failed");
      }
      const cause = checkSummary(result, record, previous.history.length, ratio, previousTokens.recorded);
      if (cause) return failed(cause);
      let firstKeptEntryId: string | null | undefined = result.firstKeptEntryId ?? preparation.firstKeptEntryId;
      const summaryOverhead = { ...overhead, summary: Math.ceil(result.summary.length / 4) };
      const tooLarge = requestOverWindow(branch, firstKeptEntryId, window, ratio, summaryOverhead, live);
      if (tooLarge) record.requestTooLarge = tooLarge;
      // Between turns, what Pi's cut keeps may be over the window by itself (an earlier turn too big to send, which
      // ended with the note above): the next request could never be sent, so whole turns that fit are kept instead, and
      // when not even the newest fits, nothing is (null): never an answer without its question.
      const cutAt = branch.findIndex((entry) => entry.id === firstKeptEntryId);
      if (!live && window > 0 && cutAt >= 0) {
        const kept = Math.ceil((visibleTokens(branch, cutAt) + summaryOverhead.system + summaryOverhead.tools + summaryOverhead.summary) * ratio);
        if (kept + PI_CONTEXT_SAFETY_TOKENS > window) {
          const keepFrom = wholeTurnsCut(branch, cutAt, fallbackRoom(preparation, window, ratio, summaryOverhead));
          const messages = branch.slice(cutAt, keepFrom ?? branch.length).filter((entry) => entry.type === "message" && entry.message?.role !== "system").length;
          firstKeptEntryId = keepFrom === undefined ? null : branch[keepFrom]?.id ?? firstKeptEntryId;
          record.oversizedTurnLeftOut = { tokens: kept, window, messages };
          if (keepFrom === undefined) record.keptNothing = true;
        }
      }
      const details = result.details ?? {};
      return {
        compaction: {
          summary: result.summary,
          firstKeptEntryId,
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

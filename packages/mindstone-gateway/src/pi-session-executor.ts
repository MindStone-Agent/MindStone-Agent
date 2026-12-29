import { createMindStoneToolsStatementExtension, type OffTool } from "./pi-tools-statement-extension.js";
import { comparableText } from "./console-conversation-path.js";
import { closeSync, existsSync, mkdirSync, openSync, readFileSync, statSync, unlinkSync, utimesSync, writeFileSync } from "node:fs";
import { guardEnterpriseEndpoints } from "./enterprise-redirect-guard.js";
import { createHash, randomUUID } from "node:crypto";
import { hostname } from "node:os";
import { dirname, join, resolve } from "node:path";
import { pathToFileURL } from "node:url";
import { PI_ENABLEABLE_BUILTIN_TOOL_NAMES, ReplyStreamFilter, assistantPartText, enabledPiBuiltinTools, neutralizeProviderPayload, neutralizeProviderPayloadReport, restoreFileToolArguments, type ModelControlTokenScope } from "@mindstone-agent/core";
import { CLASSIFICATION_MODEL_CHECK_METADATA_KEY, CLASSIFICATION_REFUSAL_MARKER, checkClassifiedPayload, providerQuotaKind, type ClassificationModelCheck } from "@mindstone-agent/core";
import { guardModelRuntime } from "./classification-runtime.js";
import { crossOwnerSecretRefusal, installProviderKeySourcePolicy, providerKeySourceRefusal, providerMissingKeyMessage, refusedKeySourceProviders, withoutKeyCommandText } from "./provider-key-sources.js";
import { sinkRefusalFor } from "./egress-guard.js";
import type { AgentCompactionInput, AgentCompactionResult, ContextManagementPolicy, MindStoneChatRequest, MindStoneChatResult, MindStoneModelInfo, MindStoneModelProvider, MindStoneProviderInfo, MindStonePiCompactionConfig, MindStonePiResumeCapConfig } from "@mindstone-agent/core";
import { DELEGATE_TOOLS_METADATA_KEY, DELEGATE_TOOL_NAME, delegateParentSessionKey, delegateToolNote } from "./delegate.js";
import { PI_CONTEXT_SAFETY_TOKENS, SUMMARY_RATIO_RANGE, bindMindStoneCompactionRuntime, buildMindStonePiExtensionFactories, requestOverheadTokens, summaryWrittenTokens, turnSetAside, windowFullCompaction, windowSessionModel, type MindStoneCompactionRecord, type MindStoneCompactionRuntime, type MindStonePiBranchEntry, type MindStonePiCompactionResult, type MindStonePiExtensionFactory, type MindStoneWindowCutReport } from "./pi-context-pruning-extension.js";
import { openPiSessionManager } from "./pi-session-tree-repair.js";
import { loadPiImageProcessor, modelReadsImages, prepareTurnImages, turnImagesRequestFromMetadata, visionModelDescriber } from "./turn-images.js";
import { capPiSessionManagerOnLoad, resolvePiSessionResumeCapOptions } from "./pi-session-resume-cap.js";
import { recordPiSessionUsageEvent, recordPiCompactionUsage } from "./usage-ledger.js";
import { assertSandboxTools, createSandboxToolDefinitions, sandboxToolNames, type PiSessionSandboxOptions, type PiToolDefinition, type PiToolFactories } from "./sandbox-tools.js";

export type PiSessionResourceLoaderOptions = {
  additionalExtensionPaths?: string[];
  additionalSkillPaths?: string[];
  additionalPromptTemplatePaths?: string[];
  additionalThemePaths?: string[];
  noExtensions?: boolean;
  /** Skip Pi-discovered extensions but keep MindStone's own (#61: non-owner turns). */
  noDiscoveredExtensions?: boolean;
  noSkills?: boolean;
  noPromptTemplates?: boolean;
  noThemes?: boolean;
  noContextFiles?: boolean;
  /** MindStone-owned Pi inline extension factories. Used for parity with current MindStone's embedded runner. */
  extensionFactories?: MindStonePiExtensionFactory[];
};

/** Every Pi built-in tool name (vendor/pi coding-agent src/core/tools/index.ts, allToolNames). */
export const PI_BUILTIN_TOOL_NAMES = ["read", "bash", "powershell", "edit", "write", "grep", "find", "ls"] as const;
/** The built-ins `builtinTools` can re-enable: Pi's default active set, defined once in core. */
export { PI_ENABLEABLE_BUILTIN_TOOL_NAMES };

/**
 * Pi built-in tools to exclude from a session. Built-ins are off unless named in `builtinTools`,
 * because they run unsandboxed as the gateway user and bypass MindStone approvals
 * (GHSA-c6pf-xqf8-mf2q). Extension and custom tools are not affected.
 */
export function piSessionExcludedBuiltinTools(builtinTools?: unknown): string[] {
  const enabled = new Set(piSessionEnabledBuiltinTools(builtinTools));
  return PI_BUILTIN_TOOL_NAMES.filter((name) => !enabled.has(name));
}

/** The built-ins actually enabled: known, enableable names only. Anything else (a non-array, a typo) enables nothing. */
export function piSessionEnabledBuiltinTools(builtinTools?: unknown): string[] {
  return enabledPiBuiltinTools(builtinTools);
}

type PiToolInfoLike = { name: string; sourceInfo?: { source?: string; path?: string } };

/**
 * Fail closed if a session offers a Pi built-in that was not enabled. Guards against a vendor
 * bump adding a built-in or renaming the excludeTools option, which Pi would otherwise ignore silently.
 */
export function assertNoUnexpectedPiBuiltinTools(session: { getAllTools?(): PiToolInfoLike[] }, builtinTools?: unknown): void {
  if (typeof session.getAllTools !== "function") {
    throw new Error("Pi session has no getAllTools(); cannot verify that built-in tools are excluded");
  }
  const enabled = new Set(piSessionEnabledBuiltinTools(builtinTools));
  const unexpected = session.getAllTools()
    .filter((tool) => (tool.sourceInfo?.source === "builtin"
      || (tool.sourceInfo as { path?: string } | undefined)?.path?.startsWith("<builtin:")
      || (PI_BUILTIN_TOOL_NAMES as readonly string[]).includes(tool.name)) && !enabled.has(tool.name))
    .map((tool) => tool.name);
  if (unexpected.length > 0) {
    throw new Error(`Pi session offers built-in tools that are not enabled: ${unexpected.join(", ")}`);
  }
}

export type PiSessionExecutorOptions = PiSessionResourceLoaderOptions & {
  /** MindStone context policy used to derive safe Pi-side inline extension parity. */
  contextManagement?: ContextManagementPolicy;
  /** Session-local Pi native compaction settings for the isolated route. */
  compaction?: MindStonePiCompactionConfig;
  /** Cap Pi SessionManager's in-memory branch after open without rewriting the session file. */
  resumeCap?: MindStonePiResumeCapConfig;
  projectRoot?: string;
  agentDir?: string;
  sessionDir?: string;
  cwd?: string;
  defaultProvider?: string;
  defaultModel?: string;
  /**
   * Pi built-in tools to enable. Defaults to none; see piSessionExcludedBuiltinTools. The caller picks the
   * setting for its surface (#49): routing.pi.builtinTools for the local terminal, routing.pi.gatewayBuiltinTools
   * for turns the gateway runs.
   */
  builtinTools?: unknown;
  /**
   * Load Pi project resources from the working directory's `.pi` folder (the terminal passes
   * routing.pi.trustProjectResources; the gateway never sets it). Anything but true leaves them out (#49).
   * Context files (AGENTS.md, CLAUDE.md) are not covered: noContextFiles controls those.
   */
  trustProjectResources?: unknown;
  /**
   * Sandbox mode (#218): the named built-ins run in the sandbox container instead of the gateway,
   * as SDK tools Pi can't let an extension replace; every other built-in is excluded, and a session
   * that doesn't hold exactly the sandbox's tools is refused. `builtinTools` is ignored when set.
   */
  sandbox?: PiSessionSandboxOptions;
  /**
   * False when the turn is not the owner's (#61). The tools statement tells an owner with no tools where
   * tools are set up, and anyone else to ask an administrator. Unset means the owner: the CLI and the
   * terminal UI are the owner's own.
   */
  ownerTurn?: boolean;
  /** Tools and connectors off on this install (#462), named in the owner's tools statement with where they are turned on. */
  offTools?: readonly OffTool[];
};

type PiModel = {
  id: string;
  name: string;
  provider: string;
  contextWindow: number;
  maxTokens: number;
};

type PiRegistry = {
  getAll(): PiModel[];
  getAvailable(): PiModel[];
  find(provider: string, modelId: string): PiModel | undefined;
  getProviderDisplayName(provider: string): string;
  getProviderAuthStatus(provider: string): { configured: boolean; source?: string; label?: string };
  hasConfiguredAuth?(model: PiModel): boolean;
};

type PiResourceLoader = { reload(): Promise<void> };

type PiSettingsManagerLike = {
  getCompactionEnabled?(): boolean;
  getCompactionReserveTokens?(model?: { provider: string; id: string }): number;
  getCompactionKeepRecentTokens?(model?: { provider: string; id: string }): number;
  applyOverrides?(overrides: { compaction: { enabled?: boolean; reserveTokens?: number; keepRecentTokens?: number; modelOverrides?: Record<string, { keepRecentTokens: number }> } }): void;
  setCacheWarmingMode?(mode: string): void;
};

/**
 * Pi 0.87 warms the provider's prompt cache during long runs by default, with
 * extra paid requests (#128 review). MindStone's isolated agent dir turns it
 * off unless its settings.json names a mode, so an owner can still opt in.
 * Pi reads this from the agent dir's settings file only, so it is written there.
 */
const CACHE_WARMING_MODES = ["off", "streaming", "idle"];

export function disablePiCacheWarmingUnlessSet(input: { settingsManager: PiSettingsManagerLike; agentDir: string }): boolean {
  // Only a valid mode in a file that parses counts as the owner's choice. In
  // every other case (an empty or unparseable file included) the session's
  // mode is set off. A BOM is stripped, as Pi does; when Pi couldn't load the
  // file, its save() leaves the file untouched, so only the session changes
  // (#130 review).
  const path = join(input.agentDir, "settings.json");
  let settings: unknown = {};
  if (existsSync(path)) {
    try {
      settings = JSON.parse(readFileSync(path, "utf8").replace(/^\uFEFF/, ""));
    } catch {
      settings = undefined;
    }
  }
  if (settings && typeof settings === "object" && !Array.isArray(settings)
    && CACHE_WARMING_MODES.includes((settings as Record<string, unknown>).cacheWarming as string)) return false;
  input.settingsManager.setCacheWarmingMode?.("off");
  return true;
}

export const DEFAULT_PI_COMPACTION_RESERVE_TOKENS_FLOOR = 20_000;

function nonNegativeInt(value: unknown): number | undefined {
  return typeof value === "number" && Number.isFinite(value) && value >= 0 ? Math.floor(value) : undefined;
}

function positiveInt(value: unknown): number | undefined {
  return typeof value === "number" && Number.isFinite(value) && value > 0 ? Math.floor(value) : undefined;
}

/**
 * The most Pi may keep after a cut on a model (#642): half of what its threshold (the window less the reserve) leaves
 * beside the request's overhead (the system prompt and the tool schemas, characters / 4, once the session has them),
 * or a quarter of what the window leaves beside that overhead when the reserve leaves no threshold. Pi finds a cut only
 * where more than keepRecentTokens (characters / 4) come after it (compaction.ts, findProjectedCutPoint); on a small
 * window a conversation can overflow the provider's count while it is still under that, and then Pi prepares no
 * compaction at all (agent-session.ts, _runAutoCompaction). This makes a cut likelier; it can't make one certain,
 * since the provider's count can be above characters / 4. A turn that still ends at the window gets the gateway's
 * note and its compaction after it (windowFullCompaction).
 */
export function piKeepRecentBound(contextWindow: number | undefined, reserveTokens: number, overheadTokens = 0): number | undefined {
  if (typeof contextWindow !== "number" || !Number.isFinite(contextWindow) || contextWindow <= 0) return undefined;
  const overhead = Math.max(0, Number.isFinite(overheadTokens) ? overheadTokens : 0);
  const threshold = contextWindow - Math.max(0, reserveTokens) - overhead;
  return Math.max(1, Math.floor(threshold > 0 ? threshold / 2 : (contextWindow - overhead) / 4));
}

/**
 * Once the session exists (#642): Pi's keep-recent room bounded again with the request's overhead (piKeepRecentBound),
 * plain and per model. Only keepRecentTokens is touched, and only lowered; Pi reads its settings when it compacts.
 */
export function boundPiKeepRecentByOverhead(input: {
  settingsManager: PiSettingsManagerLike;
  model: { provider: string; id: string; contextWindow?: number };
  overheadTokens: number;
}): number | undefined {
  const plainReserve = input.settingsManager.getCompactionReserveTokens?.();
  const modelReserve = input.settingsManager.getCompactionReserveTokens?.(input.model);
  const reserve = typeof modelReserve === "number" ? modelReserve : typeof plainReserve === "number" ? plainReserve : 0;
  // Pi keeps 4,096 of the window for the reply (PI_CONTEXT_SAFETY_TOKENS), beside the instructions and tools.
  const bound = piKeepRecentBound(input.model.contextWindow, reserve, input.overheadTokens + PI_CONTEXT_SAFETY_TOKENS);
  if (bound === undefined) return undefined;
  const overrides: { keepRecentTokens?: number; modelOverrides?: Record<string, { keepRecentTokens: number }> } = {};
  const plain = input.settingsManager.getCompactionKeepRecentTokens?.();
  if (typeof plain === "number" && plain > bound) overrides.keepRecentTokens = bound;
  const forModel = input.settingsManager.getCompactionKeepRecentTokens?.(input.model);
  if (typeof forModel === "number" && forModel > bound) overrides.modelOverrides = { [`${input.model.provider}/${input.model.id}`]: { keepRecentTokens: bound } };
  if (Object.keys(overrides).length > 0) input.settingsManager.applyOverrides?.({ compaction: overrides });
  return bound;
}

export function applyPiSessionCompactionSettings(input: {
  settingsManager: PiSettingsManagerLike;
  compaction?: MindStonePiCompactionConfig;
  /** The session's model: its window bounds what Pi keeps after a cut (piKeepRecentBound). */
  model?: { provider: string; id: string; contextWindow?: number };
}): {
  didOverride: boolean;
  compaction: { enabled?: boolean; thresholdCompaction: boolean; reserveTokens?: number; keepRecentTokens?: number };
} {
  const currentEnabled = input.settingsManager.getCompactionEnabled?.();
  const currentReserveTokens = input.settingsManager.getCompactionReserveTokens?.();
  const currentKeepRecentTokens = input.settingsManager.getCompactionKeepRecentTokens?.();
  const reserveTokensFloor = nonNegativeInt(input.compaction?.reserveTokensFloor) ?? DEFAULT_PI_COMPACTION_RESERVE_TOKENS_FLOOR;
  const configuredReserveTokens = nonNegativeInt(input.compaction?.reserveTokens);
  const configuredKeepRecentTokens = positiveInt(input.compaction?.keepRecentTokens);
  // enabled: false turns off Pi's threshold compaction only: MindStone's extension cancels it
  // (createMindStoneThresholdCompactionOffExtension). Pi's own switch stays on, because it also gates
  // Pi's overflow recovery, the compact-and-retry that keeps an over-limit request from failing (#507).
  const targetEnabled = input.compaction?.enabled === true ? true : currentEnabled;
  const targetReserveTokens = Math.max(configuredReserveTokens ?? currentReserveTokens ?? 0, reserveTokensFloor);
  // A per-model reserve in Pi's settings wins over the plain one (settings-manager.ts, getCompactionTokenSetting), so it
  // sets the model's threshold, and the bound, when there is one.
  const modelReserveTokens = input.model ? input.settingsManager.getCompactionReserveTokens?.(input.model) : undefined;
  const thresholdReserveTokens = typeof modelReserveTokens === "number" && modelReserveTokens !== currentReserveTokens ? modelReserveTokens : targetReserveTokens;
  const keepRecentBound = piKeepRecentBound(input.model?.contextWindow, thresholdReserveTokens);
  const wantedKeepRecentTokens = configuredKeepRecentTokens ?? currentKeepRecentTokens;
  const targetKeepRecentTokens = keepRecentBound !== undefined && wantedKeepRecentTokens !== undefined ? Math.min(wantedKeepRecentTokens, keepRecentBound) : wantedKeepRecentTokens;
  const overrides: { enabled?: boolean; reserveTokens?: number; keepRecentTokens?: number; modelOverrides?: Record<string, { keepRecentTokens: number }> } = {};

  if (targetEnabled !== undefined && targetEnabled !== currentEnabled) overrides.enabled = targetEnabled;
  if (targetReserveTokens > 0 && targetReserveTokens !== currentReserveTokens) overrides.reserveTokens = targetReserveTokens;
  if (targetKeepRecentTokens !== undefined && targetKeepRecentTokens !== currentKeepRecentTokens) overrides.keepRecentTokens = targetKeepRecentTokens;
  // A per-model setting in Pi's settings wins over the plain one (settings-manager.ts, getCompactionTokenSetting): it is
  // bounded the same way.
  if (input.model && keepRecentBound !== undefined) {
    const forModel = input.settingsManager.getCompactionKeepRecentTokens?.(input.model);
    if (typeof forModel === "number" && forModel > keepRecentBound) {
      overrides.modelOverrides = { [`${input.model.provider}/${input.model.id}`]: { keepRecentTokens: keepRecentBound } };
    }
  }

  if (Object.keys(overrides).length > 0) {
    input.settingsManager.applyOverrides?.({ compaction: overrides });
  }

  return {
    didOverride: Object.keys(overrides).length > 0,
    compaction: {
      enabled: targetEnabled,
      thresholdCompaction: input.compaction?.enabled !== false,
      reserveTokens: targetReserveTokens > 0 ? targetReserveTokens : undefined,
      keepRecentTokens: targetKeepRecentTokens,
    },
  };
}

/** Pi's model and auth runtime (Pi 0.87, #127); the registry is its synchronous view. */
type PiModelRuntime = object;

type PiSessionModules = {
  createAgentSession: (options?: Record<string, unknown>) => Promise<{ session: PiAgentSession; modelFallbackMessage?: string }>;
  ModelRuntime: { create(options: { authPath: string; modelsPath: string | null; allowModelNetwork?: boolean }): Promise<PiModelRuntime> };
  DefaultResourceLoader: new (options: Record<string, unknown>) => PiResourceLoader;
  ModelRegistry: new (runtime: PiModelRuntime) => PiRegistry;
  SessionManager: { open(path: string, sessionDir?: string, cwdOverride?: string): unknown };
  SettingsManager: { create(cwd?: string, agentDir?: string, options?: { projectTrusted?: boolean }): unknown };
  tools: PiToolFactories;
  /** Pi's own compaction call (vendor/pi/packages/coding-agent/src/core/compaction/compaction.ts), run by the gateway's compaction handler (#642). */
  compact: PiCompactFunction;
  /** Pi's overflow classifier (vendor/pi/packages/ai/src/utils/overflow.ts), or undefined when it couldn't be loaded (#642). */
  isContextOverflow?: PiContextOverflowCheck;
};

/** Pi's isContextOverflow: whether an assistant message is a context overflow (a provider's refusal, or its usage). */
export type PiContextOverflowCheck = (message: unknown, contextWindow?: number) => boolean;

type PiCompactFunction = (
  preparation: unknown,
  model: unknown,
  apiKey: string | undefined,
  headers: Record<string, string> | undefined,
  customInstructions: string | undefined,
  signal: AbortSignal | undefined,
  thinkingLevel: string | undefined,
  streamFn: unknown,
  env: Record<string, string> | undefined,
  retry: unknown,
  callbacks?: unknown,
) => Promise<MindStonePiCompactionResult>;

type PiAgentMessage = {
  role?: string;
  content?: unknown;
};

type PiAgentEvent = {
  type?: string;
  message?: PiAgentMessage;
  messages?: PiAgentMessage[];
  assistantMessageEvent?: unknown;
  toolName?: string;
  toolCallId?: string;
  args?: unknown;
  result?: unknown;
  partialResult?: unknown;
  isError?: boolean;
  reason?: string;
  willRetry?: boolean;
  aborted?: boolean;
  errorMessage?: string;
  attempt?: number;
  maxAttempts?: number;
  delayMs?: number;
  success?: boolean;
  finalError?: string;
  steering?: readonly unknown[];
  followUp?: readonly unknown[];
  name?: string;
  level?: string;
};

export const PI_SESSION_EVENT_CALLBACK_METADATA_KEY = "__mindstonePiSessionEventCallback";

export type PiSessionEventCallbackPayload = {
  summary: PiSessionEventSummary;
  textDelta?: string;
};

export type PiSessionEventCallback = (payload: PiSessionEventCallbackPayload) => void;

export type PiSessionEventSummary = {
  type: string;
  /** The status line for a tool call that has one (#177: "Asked <agent>: …" for delegate). */
  toolNote?: string;
  messageRole?: string;
  messageTextChars?: number;
  assistantTextChars?: number;
  assistantStreamEventType?: string;
  assistantStreamDeltaChars?: number;
  assistantStreamContentChars?: number;
  assistantStreamContentIndex?: number;
  stopReason?: string;
  errorMessage?: string;
  toolName?: string;
  toolCallId?: string;
  toolArgsKeys?: string[];
  toolResultTextChars?: number;
  toolResultIsError?: boolean;
  compactionReason?: string;
  compactionWillRetry?: boolean;
  compactionAborted?: boolean;
  retryAttempt?: number;
  retryMaxAttempts?: number;
  retryDelayMs?: number;
  retrySuccess?: boolean;
  queueSteeringCount?: number;
  queueFollowUpCount?: number;
  sessionName?: string;
  thinkingLevel?: string;
  messagesCount?: number;
  willRetry?: boolean;
};

type PiSessionEventCapture = {
  events: PiSessionEventSummary[];
  /** Each compaction the session finished or gave up this turn (#510), kept apart from `events`, which is capped. */
  compactions: Array<{ reason?: string; aborted: boolean; failed: boolean; willRetry: boolean; fallback: boolean }>;
  eventCounts: Record<string, number>;
  assistantTexts: string[];
  /** Each assistant message that ended with text, in order; `brokeOff`: its model call failed or was aborted. */
  assistantMessages: Array<{ text: string; brokeOff: boolean }>;
  lastAssistantText?: string;
  /**
   * The text of the latest assistant message seen, empty when that message
   * had none (e.g. it only called a tool). Unlike lastAssistantText it never
   * falls back to an earlier message's text.
   */
  finalAssistantText?: string;
  /** How the latest model call ended: its stop reason, and how many tool calls its message carried. Unset until a call has ended. */
  finalAssistantCall?: { stopReason?: string; toolCalls: number };
  /** True once any model call of this turn that ended normally carried a tool call, or any tool run of this turn ended. */
  toolCalled?: boolean;
};

/**
 * The part of Pi's Agent this file touches: its provider-payload hook, read on every run, its
 * stream function, which Pi's compaction and summaries call directly, and its hook before each tool
 * call, whose validated arguments are the ones the tool runs with.
 */
type PiAgentLike = {
  onPayload?: (payload: unknown, model: unknown) => unknown;
  streamFunction?: (model: unknown, context: unknown, options?: Record<string, unknown>) => unknown;
  beforeToolCall?: (context: { toolCall?: { name?: unknown }; args?: unknown }, signal?: AbortSignal) => Promise<unknown>;
};

type PiAgentSession = {
  agent?: PiAgentLike;
  /** The session's model runtime (Pi's public getter): where Pi's own compaction gets a summary request's auth. */
  modelRuntime?: { getAuth?(model: unknown, overrides?: { signal?: AbortSignal }): Promise<{ auth?: { apiKey?: string; headers?: Record<string, string | null>; baseUrl?: string }; env?: Record<string, string> } | undefined> };
  thinkingLevel?: string;
  prompt(text: string, options?: Record<string, unknown>): Promise<void>;
  compact?(customInstructions?: string): Promise<unknown>;
  abort?(): Promise<void>;
  /** Cancels the wait before Pi's next automatic retry of a failed model call. */
  abortRetry?(): void;
  subscribe?(listener: (event: PiAgentEvent) => void): () => void;
  dispose(): void;
  messages?: PiAgentMessage[];
  state?: { messages?: PiAgentMessage[]; model?: PiModel };
  sessionId?: string;
  sessionFile?: string;
};

function projectRootFromEnv(): string {
  return resolve(process.env.MINDSTONE_AGENT_ROOT ?? process.cwd());
}

async function importFromProject<T>(projectRoot: string, path: string): Promise<T> {
  return import(pathToFileURL(join(projectRoot, path)).href) as Promise<T>;
}

/**
 * Neutralize media-placeholder tokens in the model requests this session sends: both shapes with an
 * image, only DeepSeek's `<｜…image…｜>` form to a DeepSeek model with no image, nothing otherwise
 * (see model-control-tokens.ts in core; #549). It wraps Pi's own hook, so extensions'
 * before_provider_request handlers run first, and sees the wire format: system prompt, history,
 * tool results and tool-call arguments. The session's stored messages are not changed.
 *
 * Pi's compaction and branch summaries call the agent's stream function without onPayload, and
 * their request carries the session's history as text, so a token in it fails them too. The stream
 * function is wrapped to give such a call the neutralizer only: it doesn't run extensions' hooks or
 * the classification backstop, which Pi never ran for it (the classified runtime still checks the
 * model). A call that brings its own onPayload (a turn) keeps it: that hook runs on every request of the call and its
 * result is sent, and only the call's first request is read for its output limit (#755).
 *
 * The model sees rewritten tokens full-width, so it can copy that form into an edit or write. Before
 * each tool call runs, its file-content arguments get the raw form back for what the latest turn
 * request rewrote (restoreFileToolArguments in core), and nothing when it rewrote nothing.
 */
function piModelId(model: unknown): string {
  const record = model as { provider?: unknown; id?: unknown } | undefined;
  return record && typeof record.provider === "string" && typeof record.id === "string" ? `${record.provider}/${record.id}` : "unknown/unknown";
}

/**
 * The output limit a provider request sets (#755): the first whole number above 0 among the fields Pi writes it to.
 * `max_output_tokens` (OpenAI and Azure OpenAI Responses), `max_completion_tokens` then `max_tokens` (OpenAI-compatible
 * completions, either field, and Anthropic's `max_tokens`), `config.maxOutputTokens` (Google and Vertex),
 * `inferenceConfig.maxTokens` (Bedrock) and `maxTokens` (Mistral). Anything else, such as OpenAI Codex's request, which
 * sends no limit, gives undefined.
 */
export function piSentOutputLimit(payload: unknown): number | undefined {
  if (!payload || typeof payload !== "object") return undefined;
  const request = payload as Record<string, unknown>;
  const limit = (value: unknown): number | undefined => (typeof value === "number" && Number.isInteger(value) && value > 0 ? value : undefined);
  const field = (holder: unknown, key: string): unknown => (holder && typeof holder === "object" ? (holder as Record<string, unknown>)[key] : undefined);
  return limit(request.max_output_tokens)
    ?? limit(request.max_completion_tokens)
    ?? limit(request.max_tokens)
    ?? limit(field(request.config, "maxOutputTokens"))
    ?? limit(field(request.inferenceConfig, "maxTokens"))
    ?? limit(request.maxTokens);
}

/**
 * The output limits a session's turn calls sent (#755, guardPiSessionProviderPayloads). Each call's limit is the one
 * its first request sent: Pi's cache warmer replays a call's request with maxTokens 1 while its reply streams (and
 * between turns), through the same onPayload, and that replay is never read as the call's limit. `messageEnded()` is
 * called when an assistant message ends and keeps the newest call's limit then; `inForce()` gives that kept limit, so a
 * request sent after the message (a later call's, or a cache warmer replay) never changes what the message is read
 * against.
 */
export interface PiSentOutputLimits {
  messageEnded(): void;
  inForce(): number | undefined;
}

export function guardPiSessionProviderPayloads(session: { agent?: PiAgentLike }): PiSentOutputLimits {
  // The limit the newest turn call's first request sent, and the one kept when the latest assistant message ended.
  let latestSentLimit: number | undefined;
  let sentLimitAtMessageEnd: number | undefined;
  const limits: PiSentOutputLimits = {
    messageEnded: () => { sentLimitAtMessageEnd = latestSentLimit; },
    inForce: () => sentLimitAtMessageEnd,
  };
  const agent = session.agent;
  if (!agent) return limits;
  const prior = agent.onPayload;
  // What the latest turn request had rewritten: the tool calls that follow answer that request, so
  // its scope is what the model saw full-width, and the only thing restored.
  let lastRewrite: ModelControlTokenScope = "none";
  agent.onPayload = async (payload, model) => {
    const next = prior ? await prior(payload, model) : undefined;
    const report = neutralizeProviderPayloadReport(next === undefined ? payload : next, model);
    lastRewrite = report.scope;
    const outgoing = report.payload;
    // Data classification's backstop (#324 PR 3, §3.4 M3): detectors over the whole request, with the
    // turn's level, against the model actually called. Off (no scope), nothing is read.
    const refused = checkClassifiedPayload(piModelId(model), outgoing);
    if (refused) throw new Error(CLASSIFICATION_REFUSAL_MARKER);
    return outgoing;
  };
  const stream = agent.streamFunction;
  if (typeof stream === "function") {
    agent.streamFunction = (model, context, options) => {
      const turnPayload = options?.onPayload as ((payload: unknown, model: unknown) => unknown) | undefined;
      // A call with no onPayload of its own (Pi's compaction and branch summaries) gets the neutralizer only, and
      // sends no limit the rule reads.
      if (!turnPayload) return stream.call(agent, model, context, { ...options, onPayload: (payload: unknown, model: unknown) => neutralizeProviderPayload(payload, model) });
      // A turn call (a reply, a call after tool results, Pi's retry): its limit is the one its first request sent. Pi's cache warmer
      // is started with this call's options (sdk.ts) and replays them with maxTokens 1 through the same onPayload, so
      // every later request of the call is passed on and never read.
      latestSentLimit = undefined;
      let read = false;
      return stream.call(agent, model, context, {
        ...options,
        onPayload: async (payload: unknown, payloadModel: unknown) => {
          const outgoing = await turnPayload(payload, payloadModel);
          if (!read) {
            read = true;
            latestSentLimit = piSentOutputLimit(outgoing === undefined ? payload : outgoing);
          }
          return outgoing;
        },
      });
    };
  }
  // The way back: an edit or write tool call's file content gets the raw form of what that request
  // rewrote, before the tool runs (the built-ins and the sandbox's alike) and before extensions'
  // tool_call handlers see it. Nothing rewritten, nothing restored.
  const priorBeforeToolCall = agent.beforeToolCall;
  agent.beforeToolCall = async (context, signal) => {
    restoreFileToolArguments(context?.toolCall?.name, context?.args, lastRewrite);
    return priorBeforeToolCall ? priorBeforeToolCall.call(agent, context, signal) : undefined;
  };
  return limits;
}

/** Which of Pi's two summary calls a request is (compaction.ts): the history ("<conversation>") or a split turn's prefix. */
function summaryCallKind(context: unknown): "history" | "turnPrefix" | undefined {
  // The request is the system prompt and one user message (compaction.ts, buildSummarizationContext).
  const first = (context as { messages?: Array<{ role?: unknown; content?: unknown }> } | undefined)?.messages?.find((message) => message.role === "user")?.content;
  const text = typeof first === "string" ? first : Array.isArray(first) ? first.map((part) => (typeof (part as { text?: unknown })?.text === "string" ? (part as { text: string }).text : "")).join("") : "";
  if (text.startsWith("<conversation>")) return "history";
  if (text.startsWith("# Conversation")) return "turnPrefix";
  return undefined;
}

/**
 * The compaction runtime a session's compaction handler runs with (#642, pi-context-pruning-extension.ts). It calls
 * Pi's own `compact()` as Pi's default compaction calls it (agent-session.ts, `_runDefaultCompaction` and
 * `_getSummarizationRequestAuth`): with the session's stream function, which carries the gateway's guards on every
 * model call; with the auth the session's model runtime gives the model (sent without it when that fails, as Pi does);
 * with the session's thinking level, retry settings and retry callbacks (Pi's `_summarizationRetryCallbacks`, so a
 * retried summary call is reported as Pi reports it). The stream is watched only to read each summary call's own
 * output tokens: Pi adds the history's and the turn prefix's together. `omit` writes Pi's context edits on the session.
 */
export function piSessionCompactionRuntime(input: {
  session: PiAgentSession;
  compact: PiCompactFunction;
  settingsManager: unknown;
  sessionManager: unknown;
  /** Whether the turn's run has started (Pi's agent_start): before it, the newest turn in the session is a finished one. */
  turnStarted(): boolean;
  onFailure(message: string): void;
  /** The turn's own request is over the window by itself: nothing was compacted (#642). */
  onRequestTooLarge?(size: { tokens: number; window: number }, reason?: string): void;
}): MindStoneCompactionRuntime {
  return {
    turnInProgress: input.turnStarted,
    async summarize({ model, preparation, customInstructions, signal, reason }) {
      const streamFn = input.session.agent?.streamFunction;
      if (typeof streamFn !== "function") throw new Error("the session has no model stream to summarize with");
      let requestModel = model;
      let apiKey: string | undefined;
      let headers: Record<string, string> | undefined;
      let env: Record<string, string> | undefined;
      try {
        const result = await input.session.modelRuntime?.getAuth?.(model, { signal });
        if (result?.auth) {
          if (result.auth.baseUrl) requestModel = { ...(model as object), baseUrl: result.auth.baseUrl };
          apiKey = result.auth.apiKey;
          headers = result.auth.headers
            ? Object.fromEntries(Object.entries(result.auth.headers).filter((entry): entry is [string, string] => entry[1] !== null))
            : undefined;
          env = result.env;
        }
      } catch (error) {
        if (signal?.aborted) throw error;
      }
      const retry = (input.settingsManager as { getRetrySettings?(): unknown }).getRetrySettings?.();
      // Pi's own callbacks, a private method of its session: if they can't be had, the call runs without them.
      let callbacks: unknown;
      try {
        const retryCallbacksOf = (input.session as { _summarizationRetryCallbacks?: (source: unknown) => unknown })._summarizationRetryCallbacks;
        callbacks = typeof retryCallbacksOf === "function" ? retryCallbacksOf.call(input.session, { source: "compaction", reason: reason ?? "manual" }) : undefined;
      } catch {
        callbacks = undefined;
      }
      const callOutputs: { history?: number; turnPrefix?: number } = {};
      const measured = async (callModel: unknown, context: unknown, options?: Record<string, unknown>): Promise<unknown> => {
        const stream = await streamFn(callModel, context, options) as { result?: () => Promise<{ usage?: { output?: unknown; reasoning?: unknown } }> };
        const kind = summaryCallKind(context);
        const result = stream?.result;
        if (kind && typeof result === "function") {
          stream.result = async () => {
            const message = await result.call(stream);
            // What the model wrote: its output less any reasoning the provider counted in it (Pi's Usage.reasoning).
            const written = summaryWrittenTokens(message?.usage);
            if (written !== undefined) callOutputs[kind] = written;
            return message;
          };
        }
        return stream;
      };
      const summary = await input.compact(preparation, requestModel, apiKey, headers, customInstructions, signal, input.session.thinkingLevel, measured, env, retry, callbacks);
      return { ...summary, callOutputs };
    },
    omit(entryIds) {
      const manager = input.sessionManager as { appendContextEdit?(targetId: string, replacement: null): string };
      for (const id of entryIds) manager.appendContextEdit?.(id, null);
    },
    noteFailure: input.onFailure,
    ...(input.onRequestTooLarge ? { requestTooLarge: input.onRequestTooLarge } : {}),
  };
}

/** What a turn did to what the model was sent (#510): the sliding window's cuts and Pi's compactions. */
export type PiSessionTurnContext = { contextPruned: unknown[]; compactions: unknown[] };
const turnContextOfError = new WeakMap<object, PiSessionTurnContext>();
/**
 * The context report of a turn that threw (#510): a compaction stays in the session whatever happens to the turn after
 * it, so the gateway records it from the error as it does from a result. Undefined for any other error.
 */
export function piSessionTurnContextOfError(error: unknown): PiSessionTurnContext | undefined {
  return error !== null && typeof error === "object" ? turnContextOfError.get(error) : undefined;
}

function compactionRecordOf(result: unknown): MindStoneCompactionRecord | undefined {
  const record = (result as { details?: { mindstone?: unknown } } | undefined)?.details?.mindstone;
  return record && typeof record === "object" ? record as MindStoneCompactionRecord : undefined;
}

/** Error codes and types a provider's error may name, logged when they appear: never any other part of its text. */
const PROVIDER_ERROR_CODES = ["context_length_exceeded", "invalid_request_error", "rate_limit_exceeded", "rate_limit_error", "insufficient_quota", "authentication_error", "permission_error", "not_found_error", "overloaded_error", "server_error", "api_error", "timeout"];
/** Pi's own failure messages (vendor/pi), which carry no provider text, and how the log names them. */
const PI_COMPACTION_FAILURES: Array<[string, string]> = [
  ["generation hit the token cap and the summary is incomplete", "the summary hit its output cap"],
  ["recovery failed after one compact-and-retry attempt", "Pi's one compact-and-retry attempt was already used"],
  ["attempted to call a tool", "the summary model called a tool"],
  ["the session has no model stream to summarize with", "the session had no model stream"],
];

/**
 * A summary or compaction failure as the gateway logs it (#642): Pi's own reason when it is one of its fixed messages,
 * the gateway's own words for a model that wrote nothing, otherwise only the provider's HTTP status, a known error code
 * or type, and the message's length. A provider's own words never reach the log, masked or not: they can echo what was
 * sent.
 */
export function compactionErrorText(text: string): string {
  // The stop reason those words may carry is left out: a pi-messages backend's own event sets it, unchecked
  // (vendor/pi/packages/ai/src/api/pi-messages.ts, the "done" case).
  if (text === PI_SESSION_NO_TEXT_DETAIL || text.startsWith(`${PI_SESSION_NO_TEXT_DETAIL} (stop reason: `)) return PI_SESSION_NO_TEXT_DETAIL;
  const known = PI_COMPACTION_FAILURES.find(([phrase]) => text.includes(phrase));
  if (known) return known[1];
  const status = text.match(/(?:^|failed: )([1-5]\d\d)\b/)?.[1];
  const code = PROVIDER_ERROR_CODES.find((candidate) => text.includes(candidate));
  return ["provider error", status ? `status ${status}` : undefined, code ? `code ${code}` : undefined, `${text.length} characters`].filter(Boolean).join(", ");
}

/**
 * The gateway's log lines for a compaction that didn't go the plain way (#642), one per path: a condense ask, a
 * fallback (saying whether the summary failed or failed the length check, and how many messages it left out), and a
 * summary that failed with no fallback behind it (Pi's own error). Counts only; never what was summarized.
 */
export function piCompactionLogLines(event: PiAgentEvent, failure?: string): string[] {
  if (event.type !== "compaction_end" || event.aborted === true) return [];
  const reason = event.reason ?? "compaction";
  const record = compactionRecordOf(event.result);
  const lines: string[] = [];
  if (record?.ratioClamped) {
    lines.push(`[mindstone] [compaction] ${reason}: the summary's token ratio ${record.ratioClamped.raw.toFixed(2)} is outside ${SUMMARY_RATIO_RANGE.min} to ${SUMMARY_RATIO_RANGE.max}, so ${record.ratioClamped.used.toFixed(2)} was used`);
  }
  if (record?.condensed) {
    lines.push(`[mindstone] [compaction] ${reason}: the summary was asked to condense the earlier one (its history about ${record.previousHistoryTokens} tokens, over half of its ${record.historyBudget})`);
  }
  if (record?.notShrunk) {
    lines.push(`[mindstone] [compaction] ${reason}: the condensed summary's history didn't shrink (about ${record.notShrunk.before} tokens before, ${record.notShrunk.after} after); it is within its budget and kept`);
  }
  if (record?.path === "fallback") {
    const what = record.cause === "summary_failed"
      ? `the summary failed${failure ? ` (${compactionErrorText(failure)})` : ""}`
      : record.cause === "window_full"
      ? "the model's window was full"
      : `the summary failed the length check: over its budget (${record.historyCall === false ? "no history call" : `history about ${record.historyTokens ?? 0} of ${record.historyBudget} tokens`}${record.turnPrefixTokens !== undefined ? `, turn prefix about ${record.turnPrefixTokens} of ${record.turnPrefixBudget}` : ""})`;
    const kept = record.keptNothing
      ? "kept nothing (not even the newest whole turn fit, and an answer is never kept without its question)"
      : record.betweenTurns
      ? "kept the newest whole turns that fit"
      : record.latestExchangeOmitted
        ? "kept the turn's request whole, but not its latest tool exchange, which didn't fit with it"
        : "kept the turn's request whole";
    lines.push(`[mindstone] [compaction] ${reason}: ${what}; the fallback left out ${record.leftOut?.messages ?? 0} earlier messages without a summary, kept the earlier summary and ${kept}`);
  }
  if (record?.oversizedTurnLeftOut) {
    lines.push(`[mindstone] [compaction] ${reason}: an earlier turn of about ${record.oversizedTurnLeftOut.tokens} tokens is over the model's window of ${record.oversizedTurnLeftOut.window} by itself, so it was left out without a summary (${record.oversizedTurnLeftOut.messages} messages)${record.keptNothing ? "; not even the newest whole turn fit, so nothing was kept" : ""}`);
  }
  if (record?.requestTooLarge) {
    lines.push(`[mindstone] [compaction] ${reason}: the turn's request alone is about ${record.requestTooLarge.tokens} tokens with the system prompt, over the model's window of ${record.requestTooLarge.window}; the turn is answered with a note to shorten it or choose a model with a larger window, and nothing more is compacted`);
  }
  if (!record && typeof event.errorMessage === "string" && event.errorMessage.trim()) {
    lines.push(`[mindstone] [compaction] ${reason}: the compaction failed (${compactionErrorText(event.errorMessage)})`);
  }
  return lines;
}

/**
 * The reply to a turn that ended at the model's window with nothing written (#642): its last call stopped at "length"
 * with at most 1 token, so the model could not answer. Says how big the request was and what to do; no turn ends
 * silent.
 */
export function piMuteTurnReply(size: { tokens: number; window: number; floor?: boolean }): string {
  return `This conversation is too long for the model to answer${piWindowSizePart(size)}. Start a new chat, or split the request into smaller parts or attach long text as a file.`;
}

/** The size part with its colon, or nothing when the model's window is unknown (no number would be true). */
export function piWindowSizePart(size: { tokens: number; window: number; floor?: boolean }): string {
  return size.window > 0 ? `: ${piWindowSizeClause(size)}` : "";
}

/**
 * The size part of a window-full note (#642), the one place its numbers are worded: the request's size ("at least
 * about" when it is a floor, the failing call having carried no count), and the window with the 4,096 the model keeps
 * for its answer, so the two numbers don't read as a contradiction.
 */
export function piWindowSizeClause(size: { tokens: number; window: number; floor?: boolean }): string {
  // Never 0: with no size known, the window itself is the floor.
  const known = size.tokens > 0;
  const floor = size.floor === true ? true : !known;
  const about = floor ? "at least about" : "about";
  return `its last request was ${about} ${(known ? size.tokens : size.window).toLocaleString("en-US")} tokens, and the model can take about ${size.window.toLocaleString("en-US")} tokens in all, including about ${PI_CONTEXT_SAFETY_TOKENS.toLocaleString("en-US")} kept for its answer`;
}

/**
 * What the note says after the gateway set older messages aside (#642): to send the message again only when the
 * request itself was set aside; when it is still in view, to reply with a short message instead (re-sending it would
 * put it in front of the model twice).
 */
export function piMadeRoomAdvice(requestSetAside: boolean): string {
  return requestSetAside
    ? "Older messages have now been set aside to make room, so send your message again."
    : "Older messages were set aside to make room. Your message is still in view, so you don't need to send it again: reply with a short message, such as \"Go ahead\", to get the answer.";
}
/**
 * The session's request overhead (#642): its system prompt and its active tools' schemas, characters / 4. Zero for
 * what can't be read.
 */
export function piSessionRequestOverhead(session: unknown): { system: number; tools: number } {
  try {
    const like = session as { systemPrompt?: unknown; getAllTools?(): Array<{ name: string; description?: string; parameters?: unknown }>; getActiveToolNames?(): string[] };
    const active = new Set(like.getActiveToolNames?.() ?? []);
    const tools = (like.getAllTools?.() ?? []).filter((tool) => active.has(tool.name));
    return requestOverheadTokens(typeof like.systemPrompt === "string" ? like.systemPrompt : "", tools);
  } catch {
    return { system: 0, tools: 0 };
  }
}

function sumOverhead(overhead: { system: number; tools: number }): number {
  return overhead.system + overhead.tools;
}

/** What the last assistant message wrote (text and thinking, characters) and whether it called a tool. */
export function piAssistantOutput(message: { content?: unknown } | undefined): { written: number; calledTool: boolean } {
  let written = 0;
  let calledTool = false;
  const content = message?.content;
  if (typeof content === "string") return { written: content.trim().length, calledTool };
  for (const part of Array.isArray(content) ? content as Array<{ type?: unknown; text?: unknown; thinking?: unknown }> : []) {
    if (part?.type === "toolCall") calledTool = true;
    else if (part?.type === "text" && typeof part.text === "string") written += part.text.trim().length;
    else if (part?.type === "thinking" && typeof part.thinking === "string") written += part.thinking.trim().length;
  }
  return { written, calledTool };
}

/** The most a last call may have written and still count as stopped at the window with nothing written (#642). */
export const PI_MUTE_MAX_WRITTEN_CHARS = 8;

/** How a turn's last call showed the model's window was full (piWindowFullTurn). */
export type PiWindowFullForm = "overflow" | "length_usage" | "length_no_usage";

/**
 * Whether a turn ended because the model's window was full (#642): the one rule the note, the gateway's compaction
 * after it and the log line all use. Its last call called no tool, and:
 * - Pi's own classifier calls it an overflow (a provider's refusal as too big, a silent overflow whose input is over the
 *   window, or a length stop with no output at a full window), and it wrote nothing; or
 * - it stopped at "length", the provider reported usage, and it wrote at most 1 token in all; or it wrote more, all but
 *   at most 1 token of it reasoning, and either the request with the output reached the window less
 *   PI_CONTEXT_SAFETY_TOKENS (#750), or the call's reply budget was one Pi cut to fit the window and the output reached
 *   it (#755). With usage, characters are never counted; or
 * - it stopped at "length", the provider reported no usage, and it wrote at most PI_MUTE_MAX_WRITTEN_CHARS characters
 *   (text and thinking).
 * `budget` is the call's reply budget: `sent`, the output limit its request sent (piSentOutputLimit; undefined when it
 * sent none), and `asked`, the session model's maxTokens, which Pi cuts down to fit the window. Pi cut it when `sent` is
 * below `asked`.
 */
export function piWindowFullTurn(
  message: { stopReason?: unknown; errorMessage?: unknown; usage?: { input?: unknown; output?: unknown; cacheRead?: unknown; cacheWrite?: unknown; reasoning?: unknown }; content?: unknown } | undefined,
  contextWindow: number,
  isContextOverflow?: PiContextOverflowCheck,
  budget?: { sent?: number; asked: number },
): PiWindowFullForm | undefined {
  if (!message) return undefined;
  const output = piAssistantOutput(message);
  if (output.calledTool) return undefined;
  const count = (value: unknown): number => (typeof value === "number" && Number.isFinite(value) ? value : 0);
  const usage = { input: count(message.usage?.input), output: count(message.usage?.output), cacheRead: count(message.usage?.cacheRead), cacheWrite: count(message.usage?.cacheWrite), totalTokens: 0, reasoning: count(message.usage?.reasoning) };
  if (isContextOverflow && output.written === 0) {
    try {
      if (isContextOverflow({ ...message, usage }, contextWindow > 0 ? contextWindow : undefined)) return "overflow";
    } catch {
      // A classifier that throws is no answer: the length rules below still apply.
    }
  }
  if (message.stopReason !== "length") return undefined;
  const reported = usage.input + usage.cacheRead + usage.output > 0;
  if (reported) {
    // At most 1 token written in all: a reply budget of 1 (Pi's floor when its estimate fills the window) or the
    // provider's own window. No model with a real budget stops there.
    if (usage.output <= 1) return "length_usage";
    // More was written, all of it (or all but 1 token) reasoning: full when the request and the output reached the
    // window less the 4,096 Pi keeps out of every reply budget (#750). A stop at a budget Pi cut reaches that line only
    // when the provider counts the request at least as Pi estimated it, so it is also full when the budget its request
    // sent was below the one Pi was asked for and the output reached it (#755): the model spent all the room Pi left it.
    // A stop at a budget Pi didn't cut, or below the one sent (a provider's own cap), is answered as a reply with no text.
    const used = usage.input + usage.cacheRead + usage.cacheWrite + usage.output;
    const reasoningOnly = Math.max(0, usage.output - usage.reasoning) <= 1;
    const near = contextWindow > 0 && used >= contextWindow - PI_CONTEXT_SAFETY_TOKENS;
    const cut = budget?.sent !== undefined && budget.asked > 0 && budget.sent < budget.asked && usage.output >= budget.sent;
    return reasoningOnly && (near || cut) ? "length_usage" : undefined;
  }
  return output.written <= PI_MUTE_MAX_WRITTEN_CHARS ? "length_no_usage" : undefined;
}

/** What the note after a window-full turn says, by what the gateway could do (piWindowFullReply). */
export type PiWindowFullNote = "made_room" | "own_turn" | "no_room" | "overhead";

/**
 * The reply to a window-full turn (#642). After the gateway set older messages aside it says to send the message
 * again; when the turn's own work filled the window it says to ask for less; with nothing it could set aside it keeps
 * the earlier advice; when the instructions and tools alone are over the window it says to choose a larger one.
 */
export function piWindowFullReply(note: PiWindowFullNote, size: { tokens: number; window: number; floor?: boolean; overheadTokens?: number; reserve?: number; requestSetAside?: boolean }): string {
  if (note === "overhead") return piOverheadOverWindowReply({ tokens: size.overheadTokens ?? 0, window: size.window, reserve: size.reserve });
  if (note === "own_turn") return "This request needs more room than the model has beside this agent's instructions and tools. Ask for less at a time, or choose a model with a larger window.";
  if (note === "made_room") return `This conversation was too long for the model to answer${piWindowSizePart(size)}. ${piMadeRoomAdvice(size.requestSetAside !== false)}`;
  return piMuteTurnReply(size);
}
/** The gateway's line for a turn answered with that note (#642). */
export function piMuteTurnLogLine(size: { tokens: number; window: number; floor?: boolean }, note: PiWindowFullNote = "no_room", form?: PiWindowFullForm): string {
  const told = note === "overhead"
    ? "a note that the agent's instructions and tools are over the window, to choose a model with a larger one"
    : note === "own_turn"
      ? "a note that the request needs more room than the model has, to ask for less at a time"
      : note === "made_room"
        ? "a note that older messages were set aside, and what to send next"
        : "a note to start a new chat, split the request or attach it as a file";
  const how = form === "overflow" ? " (the provider's refusal or usage says the window was full)" : form === "length_no_usage" ? " (a length stop with no usage and nothing written)" : form === "length_usage" ? " (a length stop with at most 1 token of text written; with its reasoning, the output can be larger)" : "";
  return `[mindstone] [compaction] the turn ended without an answer${how}: its last request was ${size.floor ? "at least about" : "about"} ${size.tokens} tokens of the model's window of ${size.window}; it is answered with ${told}`;
}

/**
 * The reply to a turn whose own request is over the model's window (#642): kept whole, it can't be answered, and
 * nothing of it is cut. Says how big it is and what to do.
 */
export function piRequestTooLargeReply(tooLarge: { tokens: number; window: number }): string {
  // Never 0: a size that isn't known is left out, and so is a window that isn't.
  const size = tooLarge.tokens > 0 ? `with the model's instructions it is about ${tooLarge.tokens.toLocaleString("en-US")} tokens` : "";
  const can = tooLarge.window > 0 ? `the model can take about ${tooLarge.window.toLocaleString("en-US")} tokens in all, including about ${PI_CONTEXT_SAFETY_TOKENS.toLocaleString("en-US")} kept for its answer` : "";
  const sizes = [size, can].filter(Boolean).join(", and ");
  return `This message alone is too long for the model${sizes ? `: ${sizes}` : ""}. Shorten it, or choose a model with a larger window.`;
}

/**
 * The reply when the agent's instructions and tools alone are over the model's window (#642): no turn can be answered
 * on this model, whatever is left out, so it says to choose a larger window, not to start a new chat.
 */
export function piOverheadOverWindowReply(size: { tokens: number; window: number; reserve?: number }): string {
  // The reserve is what the verdict subtracted (windowFullCompaction: PI_CONTEXT_SAFETY_TOKENS). Never 0: a size that
  // isn't known is left out, and so is a window that isn't (and with it what the window leaves).
  const reserve = size.reserve ?? PI_CONTEXT_SAFETY_TOKENS;
  const overhead = size.tokens > 0 ? `they are about ${size.tokens.toLocaleString("en-US")} tokens` : "";
  const window = size.window > 0 ? `the model can take about ${size.window.toLocaleString("en-US")} tokens in all, which leaves less than the ${reserve.toLocaleString("en-US")} it keeps for its answer` : "";
  const sizes = [overhead, window].filter(Boolean).join(", and ");
  return `This model's window is too small for this agent's instructions and tools${sizes ? `: ${sizes}` : ""}. Choose a model with a larger window.`;
}

/**
 * The sentence the turn after a gateway compaction starts with (#642; gatewaySetAside): what was set aside, said once.
 * The turns stay in the conversation's saved history (the session file is only appended to); the model no longer sees
 * them.
 */
/**
 * The clause about the previous message (#642): only when the user's own request from that turn was set aside (not
 * when only its tool results or reply were). When that turn's own work filled the window, sending it again would fill
 * it again, so it says to ask for less instead.
 */
export function piPreviousMessageClause(setAside: { lastRequestSetAside?: boolean; ownTurnOnly?: boolean }): string {
  if (!setAside.lastRequestSetAside) return "";
  return setAside.ownTurnOnly
    ? " Your previous message was one of them: it needed more room than the model has, so it wasn't answered. Ask for less at a time."
    : " Your previous message was one of them, so it wasn't answered. Send it again if you still need an answer.";
}

export function piSetAsideSentence(setAside: { turns: number; partialTurn?: boolean; partialTurns?: number; earliest?: boolean; lastRequestSetAside?: boolean; ownTurnOnly?: boolean }): string {
  const plural = (n: number, one: string, many: string): string => (n === 1 ? one : many);
  const turns = setAside.turns;
  let what: string;
  let total: number;
  if (setAside.partialTurn) {
    // Turns set aside in part (the rest of a turn whose start was already left out, or a turn's tool exchanges with its
    // request kept) count, in part.
    const partial = Math.max(1, setAside.partialTurns ?? 1);
    total = turns + partial;
    const some = partial === 1 ? "one of them" : `${partial.toLocaleString("en-US")} of them`;
    what = turns === 0
      ? (partial === 1 ? "part of 1 turn of this conversation" : `parts of ${partial.toLocaleString("en-US")} turns of this conversation`)
      : `${total.toLocaleString("en-US")} turns of this conversation, ${some} in part`;
  } else {
    total = turns;
    const n = turns.toLocaleString("en-US");
    what = setAside.earliest ? `the ${n} earliest ${plural(turns, "turn", "turns")} of this conversation` : `${n} ${plural(turns, "turn", "turns")} of this conversation`;
  }
  const saved = total === 1 ? "It is still saved in the conversation." : "They are still saved in the conversation.";
  const last = piPreviousMessageClause(setAside);
  return `To make room, the model no longer sees ${what}. ${saved}${last}`;
}

/** The gateway's line for its compaction after a window-full note (#642): counts, ids and lengths only. */
export function piWindowFullCompactionLogLine(outcome: ReturnType<typeof windowFullCompaction>): string {
  if ("skipped" in outcome) {
    const why = outcome.skipped === "already_compacted"
      ? "it already compacted after the last note and no turn came since"
      : outcome.skipped === "overhead_over_window"
        ? `the instructions and tools alone are about ${outcome.overheadTokens} tokens, over the window`
        : "every turn already fits";
    return `[mindstone] [compaction] window_full: no compaction after the note: ${why}`;
  }
  const record = outcome.compaction.details.mindstone;
  const full = record.windowFull!;
  return `[mindstone] [compaction] window_full: the gateway compacted after the note with no model call: it set aside ${full.turns} whole ${full.turns === 1 ? "turn" : "turns"}${full.partialTurn ? " and part of another" : ""} (${record.leftOut?.messages ?? 0} ${record.leftOut?.messages === 1 ? "message" : "messages"}), ${outcome.compaction.firstKeptEntryId === null ? "kept nothing (not even the newest turn fit)" : `kept the newest whole turns from ${outcome.compaction.firstKeptEntryId}`} within about ${full.room} tokens of the ${full.window}-token window, ${full.floor ? `sized as at least the window (no count for this request), about ${full.promptTokens} prompt tokens` : `sized from the provider's count of about ${full.promptTokens} prompt tokens`}`;
}

/**
 * The gateway's line when the turn's own request is over the window by itself and the summary failed (#642): nothing
 * was compacted, and the request is left out of what later turns send.
 */
export function piRequestTooLargeLogLine(size: { tokens: number; window: number }, reason = "overflow"): string {
  return `[mindstone] [compaction] ${reason}: the turn's request alone is about ${size.tokens} tokens with the system prompt, over the model's window of ${size.window}; the summary failed, so nothing was compacted (the history stays as it was), the request is left out of what later turns send, and the turn is answered with a note to shorten it or choose a model with a larger window`;
}

/** The request-too-large record a compaction_end event carries, if any. */
export function piRequestTooLargeOf(event: PiAgentEvent): { tokens: number; window: number } | undefined {
  if (event.type !== "compaction_end" || event.aborted === true) return undefined;
  return compactionRecordOf(event.result)?.requestTooLarge;
}

function logPiCompaction(event: PiAgentEvent, failure?: string): void {
  for (const line of piCompactionLogLines(event, failure)) {
    if (line.includes(": the summary was asked to condense") || line.includes(": the condensed summary's history didn't shrink")) console.info(line);
    else console.warn(line);
  }
}

async function loadPiSessionModules(projectRoot: string): Promise<PiSessionModules> {
  // Provider key sources (GHSA-95v5-rhf2-g45c): the policy is in place before any Pi runtime exists.
  await installProviderKeySourcePolicy(projectRoot);
  const [sdk, runtime, resourceLoader, registry, sessionManager, settingsManager, tools, compaction] = await Promise.all([
    importFromProject<{ createAgentSession: PiSessionModules["createAgentSession"] }>(projectRoot, "vendor/pi/packages/coding-agent/dist/core/sdk.js"),
    importFromProject<{ ModelRuntime: PiSessionModules["ModelRuntime"] }>(projectRoot, "vendor/pi/packages/coding-agent/dist/core/model-runtime.js"),
    importFromProject<{ DefaultResourceLoader: PiSessionModules["DefaultResourceLoader"] }>(projectRoot, "vendor/pi/packages/coding-agent/dist/core/resource-loader.js"),
    importFromProject<{ ModelRegistry: PiSessionModules["ModelRegistry"] }>(projectRoot, "vendor/pi/packages/coding-agent/dist/core/model-registry.js"),
    importFromProject<{ SessionManager: PiSessionModules["SessionManager"] }>(projectRoot, "vendor/pi/packages/coding-agent/dist/core/session-manager.js"),
    importFromProject<{ SettingsManager: PiSessionModules["SettingsManager"] }>(projectRoot, "vendor/pi/packages/coding-agent/dist/core/settings-manager.js"),
    importFromProject<PiToolFactories>(projectRoot, "vendor/pi/packages/coding-agent/dist/core/tools/index.js"),
    importFromProject<{ compact: PiCompactFunction }>(projectRoot, "vendor/pi/packages/coding-agent/dist/core/compaction/index.js"),
  ]);
  return {
    createAgentSession: sdk.createAgentSession,
    ModelRuntime: runtime.ModelRuntime,
    DefaultResourceLoader: resourceLoader.DefaultResourceLoader,
    ModelRegistry: registry.ModelRegistry,
    SessionManager: sessionManager.SessionManager,
    SettingsManager: settingsManager.SettingsManager,
    tools: {
      createBashToolDefinition: tools.createBashToolDefinition,
      createReadToolDefinition: tools.createReadToolDefinition,
      createWriteToolDefinition: tools.createWriteToolDefinition,
      createEditToolDefinition: tools.createEditToolDefinition,
    },
    compact: compaction.compact,
    isContextOverflow: await loadPiContextOverflowCheck(projectRoot),
  };
}

/**
 * Pi's overflow classifier (#642), loaded with the other Pi modules. When it is missing, window-full turns are
 * recognised by their length stop only (piWindowFullTurn), and the gateway logs that once.
 */
async function loadPiContextOverflowCheck(projectRoot: string): Promise<PiContextOverflowCheck | undefined> {
  try {
    const overflow = await importFromProject<{ isContextOverflow?: unknown }>(projectRoot, "vendor/pi/packages/ai/dist/utils/overflow.js");
    if (typeof overflow.isContextOverflow === "function") return overflow.isContextOverflow as PiContextOverflowCheck;
  } catch {
    // Reported below.
  }
  console.warn("[mindstone] [compaction] Pi's overflow classifier could not be loaded: a window-full turn is recognised by its length stop only");
  return undefined;
}

function splitProviderModel(modelId: string | undefined): { provider?: string; modelId?: string } {
  if (!modelId) return {};
  const slash = modelId.indexOf("/");
  if (slash <= 0) return { modelId };
  return { provider: modelId.slice(0, slash), modelId: modelId.slice(slash + 1) };
}

/**
 * What the gateway reports for a model on this route (#519): its reply limit is the one a turn's session runs with,
 * which in sliding_window mode is at most a quarter of the window (windowSessionModel), not the catalog's maxTokens.
 * The gateway's own compaction session runs on the catalog model (its summary budget is set by Pi from the reserve,
 * not from this limit), so its result reports the same value as a turn, not what that session asked for.
 */
export function toModelInfo(model: PiModel, contextManagement?: ContextManagementPolicy): MindStoneModelInfo {
  const effective = windowSessionModel(model, contextManagement);
  return {
    id: `${model.provider}/${model.id}`,
    provider: model.provider,
    name: model.name,
    contextWindowTokens: model.contextWindow,
    maxOutputTokens: effective.maxTokens,
  };
}

export function piSessionFileForKey(sessionDir: string, sessionKey: string): string {
  return join(sessionDir, `${Buffer.from(sessionKey, "utf8").toString("base64url")}.jsonl`);
}

export function buildPiSessionResourceLoaderOptions(input: {
  cwd: string;
  agentDir: string;
  settingsManager: unknown;
  appendSystemPrompt: string[];
  options?: PiSessionResourceLoaderOptions;
}): Record<string, unknown> {
  return {
    cwd: input.cwd,
    agentDir: input.agentDir,
    settingsManager: input.settingsManager,
    appendSystemPrompt: input.appendSystemPrompt,
    additionalExtensionPaths: input.options?.additionalExtensionPaths,
    additionalSkillPaths: input.options?.additionalSkillPaths,
    additionalPromptTemplatePaths: input.options?.additionalPromptTemplatePaths,
    additionalThemePaths: input.options?.additionalThemePaths,
    noExtensions: input.options?.noExtensions,
    noSkills: input.options?.noSkills,
    noPromptTemplates: input.options?.noPromptTemplates,
    noThemes: input.options?.noThemes,
    noContextFiles: input.options?.noContextFiles,
    extensionFactories: input.options?.extensionFactories,
  };
}

const piSessionFileLocks = new Map<string, Promise<void>>();

export type PiSessionFileLockOptions = {
  /** Cross-process lock acquisition timeout. Defaults to 30 seconds. */
  timeoutMs?: number;
  /** Retry delay while another process owns the lock. Defaults to 25ms. */
  retryDelayMs?: number;
  /** Consider a lock abandoned after this age. Defaults to 10 minutes. */
  staleMs?: number;
  /** Override lock file path for tests. Defaults to `${sessionFile}.lock`. */
  lockFile?: string;
  /** The turn's abort signal: an aborted turn stops waiting for the lock at once. */
  signal?: AbortSignal;
};

const DEFAULT_PI_SESSION_LOCK_TIMEOUT_MS = 30_000;
const DEFAULT_PI_SESSION_LOCK_RETRY_DELAY_MS = 25;
const DEFAULT_PI_SESSION_LOCK_STALE_MS = 10 * 60_000;

export type PiSessionFileRepairResult = {
  repaired: boolean;
  reason: "missing" | "empty" | "no_valid_entries" | "clean" | "trailing_malformed_jsonl";
  sessionFile: string;
  backupFile?: string;
  bytesBefore?: number;
  bytesAfter?: number;
  trimmedBytes?: number;
  validEntries?: number;
};

function delay(ms: number): Promise<void> {
  return new Promise((resolveDelay) => setTimeout(resolveDelay, ms));
}

function isNodeError(error: unknown, code: string): boolean {
  return Boolean(error && typeof error === "object" && "code" in error && (error as { code?: unknown }).code === code);
}

function lockFileForSession(sessionFile: string, options?: PiSessionFileLockOptions): string {
  return options?.lockFile ?? `${sessionFile}.lock`;
}

function readLockToken(lockFile: string): string | undefined {
  try {
    const parsed = JSON.parse(readFileSync(lockFile, "utf-8")) as { token?: unknown };
    return typeof parsed.token === "string" ? parsed.token : undefined;
  } catch {
    return undefined;
  }
}

/** Lock files this process holds right now (acquired and not yet released). */
const heldPiSessionLockFiles = new Set<string>();

/**
 * Whether a lock file's holder is gone, so the lock is stale whatever its
 * age: a process on this host that no longer runs (it crashed or was
 * restarted mid-turn), or this process's own pid when this process doesn't
 * hold the lock (a restart that reused the pid, as a container's often does,
 * or a release that failed). A holder on another host, or one whose lock
 * can't be read, is never judged here; the age rule still applies to it.
 */
function lockHolderIsGone(lockFile: string): boolean {
  let parsed: { pid?: unknown; hostname?: unknown } | undefined;
  try {
    parsed = JSON.parse(readFileSync(lockFile, "utf-8")) as { pid?: unknown; hostname?: unknown };
  } catch {
    return false;
  }
  const pid = parsed?.pid;
  if (typeof pid !== "number" || !Number.isInteger(pid) || pid <= 0) return false;
  if (typeof parsed?.hostname === "string" && parsed.hostname !== hostname()) return false;
  if (pid === process.pid) return !heldPiSessionLockFiles.has(lockFile);
  try {
    process.kill(pid, 0);
    return false;
  } catch (error) {
    return isNodeError(error, "ESRCH");
  }
}

function removeLockIfHolderGone(lockFile: string): boolean {
  if (!lockHolderIsGone(lockFile)) return false;
  try {
    unlinkSync(lockFile);
  } catch (error) {
    if (!isNodeError(error, "ENOENT")) return false;
  }
  return true;
}

function removeStaleLockIfNeeded(lockFile: string, staleMs: number): boolean {
  if (staleMs <= 0) return false;
  try {
    const stat = statSync(lockFile);
    if (Date.now() - stat.mtimeMs < staleMs) return false;
    unlinkSync(lockFile);
    return true;
  } catch (error) {
    if (isNodeError(error, "ENOENT")) return true;
    return false;
  }
}

function parseJsonLine(line: string): boolean {
  if (!line.trim()) return false;
  try {
    JSON.parse(line);
    return true;
  } catch {
    return false;
  }
}

function repairBackupPath(sessionFile: string): string {
  const stamp = new Date().toISOString().replace(/[:.]/g, "-");
  return `${sessionFile}.corrupt-${stamp}.bak`;
}

/**
 * Repair only an interrupted trailing JSONL write.
 *
 * Pi's SessionManager skips malformed lines while reading, but an interrupted
 * append can leave a bad tail that future appends keep carrying forward. This
 * keeps every parseable line through the last valid entry and trims only bytes
 * after that boundary, preserving a backup of the original file. It does not
 * rewrite valid history or attempt deeper tree/session repair.
 */
export function repairPiSessionFileTailIfNeeded(sessionFile: string): PiSessionFileRepairResult {
  let content: string;
  try {
    content = readFileSync(sessionFile, "utf-8");
  } catch (error) {
    if (isNodeError(error, "ENOENT")) return { repaired: false, reason: "missing", sessionFile };
    throw error;
  }

  if (content.length === 0) return { repaired: false, reason: "empty", sessionFile, bytesBefore: 0, bytesAfter: 0, validEntries: 0 };

  let offset = 0;
  let lastValidEnd = 0;
  let validEntries = 0;
  for (const line of content.split("\n")) {
    const lineStart = offset;
    const lineEnd = lineStart + line.length;
    const nextOffset = lineEnd + 1;
    if (parseJsonLine(line)) {
      validEntries += 1;
      lastValidEnd = content.length > lineEnd && content[lineEnd] === "\n" ? nextOffset : lineEnd;
    }
    offset = nextOffset;
  }

  if (validEntries === 0) {
    return { repaired: false, reason: "no_valid_entries", sessionFile, bytesBefore: content.length, bytesAfter: content.length, validEntries };
  }
  if (!content.slice(lastValidEnd).trim()) {
    return { repaired: false, reason: "clean", sessionFile, bytesBefore: content.length, bytesAfter: content.length, validEntries };
  }

  const repaired = content.slice(0, lastValidEnd);
  const backupFile = repairBackupPath(sessionFile);
  mkdirSync(dirname(backupFile), { recursive: true });
  writeFileSync(backupFile, content, "utf-8");
  writeFileSync(sessionFile, repaired, "utf-8");
  return {
    repaired: true,
    reason: "trailing_malformed_jsonl",
    sessionFile,
    backupFile,
    bytesBefore: content.length,
    bytesAfter: repaired.length,
    trimmedBytes: content.length - repaired.length,
    validEntries,
  };
}

async function acquirePiSessionCrossProcessLock(
  sessionFile: string,
  options?: PiSessionFileLockOptions,
): Promise<() => void> {
  const lockFile = lockFileForSession(sessionFile, options);
  const timeoutMs = Math.max(1, Math.floor(options?.timeoutMs ?? DEFAULT_PI_SESSION_LOCK_TIMEOUT_MS));
  const retryDelayMs = Math.max(1, Math.floor(options?.retryDelayMs ?? DEFAULT_PI_SESSION_LOCK_RETRY_DELAY_MS));
  const staleMs = Math.max(0, Math.floor(options?.staleMs ?? DEFAULT_PI_SESSION_LOCK_STALE_MS));
  const token = randomUUID();
  const started = Date.now();
  mkdirSync(dirname(lockFile), { recursive: true });

  while (true) {
    throwIfLockWaitAborted(options?.signal, sessionFile);
    let fd: number | undefined;
    try {
      fd = openSync(lockFile, "wx", 0o600);
      writeFileSync(fd, JSON.stringify({ token, pid: process.pid, hostname: hostname(), sessionFile, createdAt: new Date().toISOString() }));
      closeSync(fd);
      fd = undefined;
      heldPiSessionLockFiles.add(lockFile);
      // Heartbeat: keep the lock's mtime fresh while it is held, so the
      // age rule (staleMs, 10 minutes by default) can't take a live lock
      // from a long turn. Touched only while the file still holds our token.
      const heartbeat = staleMs > 0
        ? setInterval(() => {
            if (readLockToken(lockFile) !== token) return;
            try {
              const now = new Date();
              utimesSync(lockFile, now, now);
            } catch {
              // gone or unwritable: the next acquirer's rules decide
            }
          }, Math.max(50, Math.floor(staleMs / 4)))
        : undefined;
      heartbeat?.unref?.();
      return () => {
        if (heartbeat) clearInterval(heartbeat);
        heldPiSessionLockFiles.delete(lockFile);
        if (readLockToken(lockFile) !== token) return;
        try {
          unlinkSync(lockFile);
        } catch (error) {
          if (!isNodeError(error, "ENOENT")) throw error;
        }
      };
    } catch (error) {
      if (fd !== undefined) closeSync(fd);
      if (!isNodeError(error, "EEXIST")) throw error;
      if (removeStaleLockIfNeeded(lockFile, staleMs)) continue;
      if (removeLockIfHolderGone(lockFile)) continue;
      if (Date.now() - started >= timeoutMs) {
        throw new Error(`Timed out waiting for Pi session file lock: ${sessionFile}`);
      }
      await delay(retryDelayMs);
    }
  }
}

function throwIfLockWaitAborted(signal: AbortSignal | undefined, sessionFile: string): void {
  if (!signal?.aborted) return;
  const error = new Error(`Aborted while waiting for Pi session file lock: ${sessionFile}`);
  error.name = "AbortError";
  throw error;
}

/** Resolves when `promise` settles, or rejects with an AbortError as soon as `signal` aborts. */
function untilSettledOrAborted(promise: Promise<unknown>, signal: AbortSignal | undefined, sessionFile: string): Promise<void> {
  const settled = promise.then(() => undefined, () => undefined);
  if (!signal) return settled;
  throwIfLockWaitAborted(signal, sessionFile);
  return new Promise<void>((resolve, reject) => {
    const onAbort = () => {
      try {
        throwIfLockWaitAborted(signal, sessionFile);
      } catch (error) {
        reject(error);
      }
    };
    signal.addEventListener("abort", onAbort, { once: true });
    void settled.then(() => {
      signal.removeEventListener("abort", onAbort);
      resolve();
    });
  });
}

export async function withPiSessionFileLock<T>(
  sessionFile: string,
  operation: () => Promise<T>,
  options?: PiSessionFileLockOptions,
): Promise<T> {
  const previous = piSessionFileLocks.get(sessionFile) ?? Promise.resolve();
  let releaseCurrent!: () => void;
  const current = new Promise<void>((resolveLock) => {
    releaseCurrent = resolveLock;
  });
  const tail = previous.catch(() => undefined).then(() => current);
  piSessionFileLocks.set(sessionFile, tail);

  let releaseCrossProcessLock: (() => void) | undefined;
  try {
    // An aborted turn stops waiting at once, behind this process's earlier
    // turn or another process's lock; its own place in the chain is released
    // in finally, so the turns behind it aren't held up.
    await untilSettledOrAborted(previous, options?.signal, sessionFile);
    releaseCrossProcessLock = await acquirePiSessionCrossProcessLock(sessionFile, options);
    return await operation();
  } finally {
    try {
      releaseCrossProcessLock?.();
    } finally {
      releaseCurrent();
      if (piSessionFileLocks.get(sessionFile) === tail) {
        piSessionFileLocks.delete(sessionFile);
      }
    }
  }
}

function textFromContent(content: unknown): string {
  if (typeof content === "string") return content;
  if (!Array.isArray(content)) return "";
  return content
    .map((part) => {
      if (typeof part === "string") return part;
      if (!part || typeof part !== "object") return "";
      const record = part as Record<string, unknown>;
      if (record.type === "text" && typeof record.text === "string") return record.text;
      return "";
    })
    .filter(Boolean)
    .join("\n");
}

function record(value: unknown): Record<string, unknown> | undefined {
  return value && typeof value === "object" && !Array.isArray(value) ? value as Record<string, unknown> : undefined;
}

function stringValue(value: unknown): string | undefined {
  return typeof value === "string" && value.trim() ? value : undefined;
}

function numberValue(value: unknown): number | undefined {
  return typeof value === "number" && Number.isFinite(value) ? value : undefined;
}

function booleanValue(value: unknown): boolean | undefined {
  return typeof value === "boolean" ? value : undefined;
}

function abortError(): Error {
  const error = new Error("aborted");
  error.name = "AbortError";
  return error;
}

function throwIfAborted(signal: AbortSignal | undefined): void {
  if (signal?.aborted) throw abortError();
}

function objectKeys(value: unknown): string[] | undefined {
  const input = record(value);
  if (!input) return undefined;
  const keys = Object.keys(input).filter(Boolean).sort();
  return keys.length > 0 ? keys.slice(0, 50) : undefined;
}

function textCharsFromResult(value: unknown): number | undefined {
  const input = record(value);
  if (!input) return undefined;
  const text = textFromContent(input.content);
  return text ? text.length : undefined;
}

function textDeltaFromAssistantStreamEvent(value: unknown): string | undefined {
  const input = record(value);
  if (!input) return undefined;
  if (input.type !== "text_delta") return undefined;
  // As the model sent it: a delta that is only a line break or a space is text too (#209).
  return typeof input.delta === "string" && input.delta ? input.delta : undefined;
}

function assistantStreamEventSummary(value: unknown): Partial<PiSessionEventSummary> {
  const input = record(value);
  if (!input) return {};
  const delta = stringValue(input.delta);
  const content = stringValue(input.content);
  const toolCall = record(input.toolCall);
  const finalMessage = record(input.message) ?? record(input.error);
  const finalText = textFromContent(finalMessage?.content).trim();
  return {
    assistantStreamEventType: stringValue(input.type),
    assistantStreamDeltaChars: delta ? delta.length : undefined,
    assistantStreamContentChars: content ? content.length : finalText ? finalText.length : undefined,
    assistantStreamContentIndex: numberValue(input.contentIndex),
    stopReason: stringValue(input.reason) ?? stringValue(finalMessage?.stopReason),
    errorMessage: stringValue(finalMessage?.errorMessage),
    toolName: stringValue(toolCall?.name),
    toolCallId: stringValue(toolCall?.id),
    toolArgsKeys: objectKeys(toolCall?.arguments),
  };
}

function messageSummary(message: PiAgentMessage | undefined): Partial<PiSessionEventSummary> {
  const input = record(message);
  const role = stringValue(message?.role);
  const text = textFromContent(message?.content).trim();
  return {
    messageRole: role,
    messageTextChars: text ? text.length : undefined,
    assistantTextChars: role === "assistant" && text ? text.length : undefined,
    stopReason: stringValue(input?.stopReason),
    errorMessage: stringValue(input?.errorMessage),
  };
}

/**
 * Request metadata key: true when the caller wants the final assistant
 * message's text only (a connector that answers every trigger, Synapse).
 */
export const PI_SESSION_FINAL_TEXT_ONLY_METADATA_KEY = "__mindstoneFinalTextOnly";

/**
 * Request metadata key: a caller's finding that the conversation's last turns
 * were taken back (a regenerated reply, an edited message: #210). It names
 * every user message the conversation held, as `piSessionUserTextHash`
 * values, oldest first: the ones that stay and the ones taken back. The
 * session moves only if those are exactly the user messages it holds.
 * `onRewound` is called once the turn that follows has been answered.
 * `onTurnInSession` is called when this turn's message is in the session when
 * the turn ends: the rewind stood, or the session did not match and the turn
 * was asked on top of it, or the session could not be put back. It is not
 * called when the session was put back to where it was, nor when the request
 * never got as far as the session. The caller keeps its record of the
 * conversation in step with the session by this call alone.
 */
export const PI_SESSION_REWIND_METADATA_KEY = "__mindstoneRewind";

export type PiSessionRewindRequest = {
  keptUserHashes: string[];
  userHashes: string[];
  /** The taken-back messages' gateway transcript entry ids, same order as userHashes, when the path knew them all (#201). Not used by the session. */
  userEntryIds?: string[];
  onRewound?: (droppedUserTurns: number) => void;
  onTurnInSession?: () => void;
  /**
   * Data classification (#324 PR 2): the turn was cleared for its model only on the conversation as
   * it is once these messages are taken back. If the session doesn't move, nothing is sent
   * (PiSessionRewindRequiredError) rather than asking on top of what the model isn't cleared for.
   */
  mustRewind?: boolean;
};

/** A rewind the turn's classification decision depended on did not happen: the turn was not sent (#324 PR 2). */
export class PiSessionRewindRequiredError extends Error {
  constructor() {
    super("the conversation could not be taken back to before the edited message, so the turn was not sent");
    this.name = "PiSessionRewindRequiredError";
  }
}

/** What stands for a user message in a rewind request: a sha256 of its trimmed text. */
export function piSessionUserTextHash(text: string): string {
  // The same comparison as the conversation's path (#278): attachment notes don't count.
  return createHash("sha256").update(comparableText(text)).digest("hex");
}

type PiSessionBranchEntry = { id?: unknown; parentId?: unknown; type?: unknown; message?: { role?: unknown; content?: unknown } };

/**
 * Where a session should continue from when its last user turns were taken
 * back. `rewind: false` unless the session's user messages are exactly the
 * kept ones followed by the taken-back ones: every one of them, in order.
 * The caller only knows what its client last sent; a session that holds
 * anything else (turns the client never sent again, a turn from another
 * surface) is not the conversation the caller means, and stays as it is.
 */
export function piSessionRewindPoint(
  branch: readonly PiSessionBranchEntry[],
  keptUserHashes: readonly string[],
  userHashes: readonly string[],
): { rewind: false } | { rewind: true; leafId: string | null; droppedUserTurns: number } {
  const users = branch.filter((entry) => entry.type === "message" && entry.message?.role === "user");
  if (userHashes.length === 0 || users.length !== keptUserHashes.length + userHashes.length) return { rewind: false };
  const expected = [...keptUserHashes, ...userHashes];
  for (let index = 0; index < users.length; index += 1) {
    if (piSessionUserTextHash(textFromContent(users[index]!.message?.content)) !== expected[index]) return { rewind: false };
  }
  const parent = users[keptUserHashes.length]!.parentId;
  if (parent !== null && parent !== undefined && typeof parent !== "string") return { rewind: false };
  return { rewind: true, leafId: typeof parent === "string" ? parent : null, droppedUserTurns: userHashes.length };
}

type PiSessionRewindManager = { getBranch?(): PiSessionBranchEntry[]; branch?(id: string): void; resetLeaf?(): void; getLeafId?(): string | null; appendCustomEntry?(customType: string, data?: unknown): string };

export type PiSessionRewind = {
  rewound: boolean;
  droppedUserTurns: number;
  /** The turn that followed was answered: the caller is told, and the rewind stands. */
  settle(): void;
  /**
   * The turn that followed was not answered: the session goes back to where
   * it was, so the turns that were taken back are in the conversation again.
   */
  undo(): void;
  /** The turn's message was handed to the session. Matters when nothing was rewound: the message is then on top of what the session held (unless an extension took the text, which the caller is not told apart from). */
  asked(): void;
};

/**
 * Applies a rewind request to an open session manager, before anything reads
 * its branch. `reopen` opens the session file again: the undo is done on the
 * session as it is on disk, since the manager in use may by then hold only
 * part of it (the resume cap drops failed model calls and old entries from
 * what is loaded, and with them the place to go back to).
 */
export function rewindPiSession(sessionManager: unknown, request: unknown, reopen?: () => unknown): PiSessionRewind {
  const none: PiSessionRewind = { rewound: false, droppedUserTurns: 0, settle: () => undefined, undo: () => undefined, asked: () => undefined };
  const wanted = request as PiSessionRewindRequest | undefined;
  if (typeof wanted !== "object" || wanted === null || !Array.isArray(wanted.userHashes) || !Array.isArray(wanted.keptUserHashes)) return none;
  const hashes = (list: unknown[]) => list.every((item) => typeof item === "string" && /^[0-9a-f]{64}$/.test(item));
  if (!hashes(wanted.userHashes) || !hashes(wanted.keptUserHashes)) return none;
  const manager = sessionManager as PiSessionRewindManager;
  if (typeof manager.getBranch !== "function" || typeof manager.branch !== "function" || typeof manager.resetLeaf !== "function") return none;
  const point = piSessionRewindPoint(manager.getBranch(), wanted.keptUserHashes, wanted.userHashes);
  let told = false;
  const turnInSession = (): void => {
    if (told) return;
    told = true;
    try {
      wanted.onTurnInSession?.();
    } catch {
      // Being told is a courtesy.
    }
  };
  // The session holds something else: it stays as it is, and the turn is asked on top of it.
  if (!point.rewind) return { ...none, asked: turnInSession };
  const previousLeafId = typeof manager.getLeafId === "function" ? manager.getLeafId() : null;
  if (point.leafId === null) manager.resetLeaf();
  else manager.branch(point.leafId);
  let done = false;
  return {
    rewound: true,
    droppedUserTurns: point.droppedUserTurns,
    asked: () => undefined,
    settle() {
      if (done) return;
      done = true;
      turnInSession();
      if (typeof wanted.onRewound !== "function") return;
      try {
        wanted.onRewound(point.droppedUserTurns);
      } catch {
        // Being told is a courtesy: the turn stands.
      }
    },
    undo() {
      if (done) return;
      done = true;
      // The session file's last entry is where it continues from when it is opened again: an entry
      // added at the old place puts the conversation back there.
      if (typeof previousLeafId !== "string") {
        turnInSession();
        return;
      }
      const putBack = (target: PiSessionRewindManager | undefined): boolean => {
        if (!target || typeof target.branch !== "function" || typeof target.appendCustomEntry !== "function") return false;
        try {
          target.branch(previousLeafId);
          target.appendCustomEntry("mindstone_rewind_undone", { droppedUserTurns: point.droppedUserTurns });
          return true;
        } catch {
          return false;
        }
      };
      let fresh: PiSessionRewindManager | undefined;
      try {
        fresh = reopen?.() as PiSessionRewindManager | undefined;
      } catch {
        fresh = undefined;
      }
      if (putBack(fresh) || putBack(manager)) return;
      // The session stays on the new branch, without the turns that were taken back. Said, because
      // the client still shows them; and the caller is told the turn is in the session.
      turnInSession();
      console.warn("[mindstone] [chat] a regenerate or edit was not answered and the session could not be put back to where it was");
    },
  };
}

/**
 * Request metadata key: a function the caller gives for a turn it may stop
 * (a streamed chat completion whose client can go away). Called once the
 * turn has been stopped, it says what the caller had already shown, or
 * returns undefined when the stop was not the caller's:
 * - `cutCallText`: the shown text of the model call that was cut. It is kept
 *   in the session as the model's message: the runtime leaves a stopped
 *   message out of what the model is sent next, and the client still shows it.
 * - `anyShown`: some of the reply was shown at all, from this call or from
 *   messages the model had finished. The turn then stands (a regenerate or
 *   edit is not put back): the client holds a reply for it.
 */
export const PI_SESSION_STOPPED_REPLY_METADATA_KEY = "__mindstoneStoppedReply";

export type PiSessionStoppedReply = { cutCallText: string; anyShown: boolean };

type PiSessionMessageEntryLike = { type?: unknown; message?: Record<string, unknown> };

/**
 * Adds `text` to an open session as an assistant message that ended normally,
 * after whatever the stopped turn left. The message is shaped like the last
 * assistant message in the session (provider, model), with no usage of its own.
 * False when the session has nothing to shape it on, or can't take it.
 */
export function keepStoppedPiSessionReply(sessionManager: unknown, text: string): boolean {
  const manager = sessionManager as { getBranch?(): PiSessionMessageEntryLike[]; appendMessage?(message: unknown): string };
  if (!text.trim() || typeof manager.getBranch !== "function" || typeof manager.appendMessage !== "function") return false;
  const like = [...manager.getBranch()].reverse().find((entry) => entry.type === "message" && entry.message?.role === "assistant")?.message;
  if (!like) return false;
  const none = (value: unknown): unknown =>
    typeof value === "number" ? 0 : Array.isArray(value) ? value.map(none) : typeof value === "object" && value !== null ? Object.fromEntries(Object.entries(value).map(([key, item]) => [key, none(item)])) : value;
  const { errorMessage: _error, diagnostics: _diagnostics, deferred: _deferred, rawStopReason: _raw, responseId: _response, ...kept } = like;
  manager.appendMessage({ ...kept, content: [{ type: "text", text }], usage: none(like.usage), stopReason: "stop", timestamp: Date.now() });
  return true;
}

/**
 * Request metadata key: true when the caller shows the reply while it is
 * written (a streamed chat completion, #209). The turn's reply is then every
 * assistant message's text, in order, with an empty line between: what the
 * caller watched appear, not only the last message.
 */
export const PI_SESSION_ALL_TEXT_METADATA_KEY = "__mindstoneAllAssistantText";

/** The gateway's own words before every failed model call's detail. */
export const PI_SESSION_MODEL_CALL_FAILED_PREFIX = "the model call failed: ";

/**
 * A turn whose model never answered: its last model call ended in an error and
 * nothing was written. `message` carries the provider's own words, as given:
 * whoever stores or sends it masks credentials first.
 */
export class PiSessionModelCallFailedError extends Error {
  constructor(detail: string) {
    super(`${PI_SESSION_MODEL_CALL_FAILED_PREFIX}${detail}`);
    this.name = "PiSessionModelCallFailedError";
  }
}

/** What a failed turn says when its model finished a call and wrote nothing (#260). */
export const PI_SESSION_NO_TEXT_DETAIL = "the model returned no text";

/**
 * A turn whose model finished and wrote nothing: no model call of the turn
 * called a tool, and its last one ended normally with no text (#260). A failed
 * turn like any other model call that never answered, with its own words in
 * place of a provider's. The words carry the call's stop reason when it was
 * not a plain stop ("length", say); the route tells only the owner the words.
 */
export class PiSessionModelNoTextError extends PiSessionModelCallFailedError {
  constructor(stopReason?: string) {
    super("");
    this.message = stopReason && stopReason !== "stop" ? `${PI_SESSION_NO_TEXT_DETAIL} (stop reason: ${stopReason})` : PI_SESSION_NO_TEXT_DETAIL;
    this.name = "PiSessionModelNoTextError";
  }
}

/**
 * True when no model call of the turn called a tool and no tool ran, and the
 * last call ended normally: with no text in the turn, the model was asked and
 * returned nothing. False when any tool was called in the turn (a turn whose
 * only output is a tool call keeps its empty reply), when no model call ended
 * at all (the text was taken before the model was asked), when the last call
 * failed or was stopped, and when it was deferred (a deferred response comes
 * back with no content yet: Pi's `createDeferredMessage` has `content: []`).
 */
export function piSessionFinishedWithoutToolCall(capture: Pick<PiSessionEventCapture, "finalAssistantCall" | "toolCalled">): boolean {
  const last = capture.finalAssistantCall;
  if (!last || capture.toolCalled) return false;
  if (last.toolCalls > 0) return false;
  return last.stopReason !== "error" && last.stopReason !== "aborted" && last.stopReason !== "deferred";
}

/**
 * True when the turn's last model call broke off: it ended in an error (#147, #551). A call a
 * client's Stop cut short ends `aborted`; the gateway stops that turn itself and answers no turn
 * for it, so that half is never what a cut-off answer reads, and it is kept only so a call that
 * broke off any other way is not mistaken for one that finished. A retry is a call of its own, so
 * this is the last attempt's; a call that ended with text or a tool call is not one. The streamed
 * reply ends on the same model-call events (the gateway's "break" events), so both answer paths
 * read one signal.
 */
export function piSessionLastCallBrokeOff(capture: Pick<PiSessionEventCapture, "finalAssistantCall">): boolean {
  const last = capture.finalAssistantCall;
  return last !== undefined && (last.stopReason === "error" || last.stopReason === "aborted");
}

/**
 * The error the turn's last model call ended in, or undefined when it ended
 * any other way (text, a tool call, nothing at all). Retries are calls of
 * their own, so this is the last attempt's.
 */
export function piSessionFinalModelError(capture: Pick<PiSessionEventCapture, "events">): string | undefined {
  for (let index = capture.events.length - 1; index >= 0; index -= 1) {
    const event = capture.events[index] as { type?: unknown; messageRole?: unknown; stopReason?: unknown; errorMessage?: unknown };
    if (event.type !== "message_end" || event.messageRole !== "assistant") continue;
    if (event.stopReason !== "error") return undefined;
    // Cut generously here: the caller masks credentials and then cuts to what it shows, in that order,
    // so a credential is never cut in half before it is masked.
    // A key command that failed is said without its text (Pi's words end with the command).
    return typeof event.errorMessage === "string" && event.errorMessage.trim() ? withoutKeyCommandText(event.errorMessage.trim()).slice(0, 4_000) : "no detail was given";
  }
  return undefined;
}

/**
 * The reply as it was shown while it was written: every assistant message's
 * text in order, an empty line between. A message whose model call broke off
 * stays, and a retry that starts with the same text carries on from it rather
 * than repeating it (`ReplyStreamFilter` decides, as it did for the live
 * text). Undefined when no message had text.
 */
export function piSessionAllText(capture: Pick<PiSessionEventCapture, "assistantMessages">): string | undefined {
  if (capture.assistantMessages.length === 0) return undefined;
  const reply = new ReplyStreamFilter();
  for (const message of capture.assistantMessages) {
    reply.push(message.text);
    reply.segmentBreak({ failed: message.brokeOff });
  }
  return reply.raw || undefined;
}

/**
 * A turn's reply. With `finalOnly` (a connector that answers every trigger,
 * #191 follow-up): the final assistant message's text only, so text written
 * between tool calls is never the reply and a turn whose final message has
 * no text replies with "" (that connector's no-answer path). Every other
 * caller keeps the last non-empty assistant text, so a turn that answers and
 * then ends on a tool call with an empty final message still returns its
 * answer.
 */
export function piSessionFinalText(
  capture: Pick<PiSessionEventCapture, "finalAssistantText" | "lastAssistantText">,
  sessionMessages: PiAgentMessage[] | undefined,
  options: { finalOnly?: boolean } = {},
): string {
  // The rule before #191, unchanged for every other caller.
  if (!options.finalOnly) return capture.lastAssistantText ?? lastAssistantText(sessionMessages);
  if (capture.finalAssistantText !== undefined) return capture.finalAssistantText;
  return lastAssistantText(sessionMessages);
}

/**
 * The newest assistant message's text, from this turn only (#642): the messages after the newest user message. Pi
 * leaves a refused attempt out of what the session holds (agent-session.ts, _omitRecoveryAttempt), so an earlier
 * turn's answer is never this turn's.
 */
function lastAssistantText(messages: PiAgentMessage[] | undefined): string {
  const list = messages ?? [];
  let start = 0;
  for (let index = list.length - 1; index >= 0; index -= 1) if (list[index]?.role === "user") { start = index + 1; break; }
  const assistant = list.slice(start).reverse().find((message) => message.role === "assistant");
  return assistantPartText(textFromContent(assistant?.content));
}

export function summarizePiSessionEvent(event: PiAgentEvent): PiSessionEventSummary {
  const type = stringValue(event.type) ?? "unknown";
  const assistantEvent = assistantStreamEventSummary(event.assistantMessageEvent);
  const message = messageSummary(event.message);
  return {
    type,
    ...message,
    ...assistantEvent,
    toolName: stringValue(event.toolName) ?? assistantEvent.toolName,
    toolCallId: stringValue(event.toolCallId) ?? assistantEvent.toolCallId,
    toolArgsKeys: objectKeys(event.args) ?? assistantEvent.toolArgsKeys,
    toolNote: type === "tool_execution_start" && stringValue(event.toolName) === DELEGATE_TOOL_NAME ? delegateToolNote(event.args) : undefined,
    toolResultTextChars: textCharsFromResult(event.result) ?? textCharsFromResult(event.partialResult),
    toolResultIsError: booleanValue(event.isError),
    compactionReason: type === "compaction_start" || type === "compaction_end" ? stringValue(event.reason) : undefined,
    compactionWillRetry: type === "compaction_end" ? booleanValue(event.willRetry) : undefined,
    compactionAborted: type === "compaction_end" ? booleanValue(event.aborted) : undefined,
    retryAttempt: type === "auto_retry_start" || type === "auto_retry_end" ? numberValue(event.attempt) : undefined,
    retryMaxAttempts: type === "auto_retry_start" ? numberValue(event.maxAttempts) : undefined,
    retryDelayMs: type === "auto_retry_start" ? numberValue(event.delayMs) : undefined,
    retrySuccess: type === "auto_retry_end" ? booleanValue(event.success) : undefined,
    queueSteeringCount: type === "queue_update" && Array.isArray(event.steering) ? event.steering.length : undefined,
    queueFollowUpCount: type === "queue_update" && Array.isArray(event.followUp) ? event.followUp.length : undefined,
    sessionName: type === "session_info_changed" ? stringValue(event.name) : undefined,
    thinkingLevel: type === "thinking_level_changed" ? stringValue(event.level) : undefined,
    messagesCount: Array.isArray(event.messages) ? event.messages.length : undefined,
    willRetry: booleanValue(event.willRetry),
    errorMessage: stringValue(event.errorMessage) ?? message.errorMessage ?? assistantEvent.errorMessage ?? stringValue(event.finalError),
  };
}

function piSessionEventCallbackFromMetadata(metadata: Record<string, unknown> | undefined): PiSessionEventCallback | undefined {
  const value = metadata?.[PI_SESSION_EVENT_CALLBACK_METADATA_KEY];
  return typeof value === "function" ? value as PiSessionEventCallback : undefined;
}

export function createPiSessionEventCapture(limit = 200): { capture: PiSessionEventCapture; record: (event: PiAgentEvent) => PiSessionEventSummary } {
  const capture: PiSessionEventCapture = { events: [], compactions: [], eventCounts: {}, assistantTexts: [], assistantMessages: [] };
  const rememberAssistantText = (message: PiAgentMessage | undefined): void => {
    if (message?.role !== "assistant") return;
    // As a part of the reply: only leading blank lines and trailing whitespace go (#416 review).
    const text = assistantPartText(textFromContent(message.content));
    capture.finalAssistantText = text;
    if (!text) return;
    if (capture.assistantTexts.at(-1) !== text) capture.assistantTexts.push(text);
    capture.lastAssistantText = text;
  };
  return {
    capture,
    record(event) {
      const type = typeof event.type === "string" ? event.type : "unknown";
      const summary = summarizePiSessionEvent(event);
      capture.eventCounts[type] = (capture.eventCounts[type] ?? 0) + 1;
      capture.events.push(summary);
      if (capture.events.length > limit) capture.events.splice(0, capture.events.length - limit);
      rememberAssistantText(event.message);
      if (type === "message_end" && event.message?.role === "assistant") {
        const blocks: unknown[] = Array.isArray(event.message.content) ? event.message.content : [];
        capture.finalAssistantCall = { stopReason: summary.stopReason, toolCalls: blocks.filter((block) => (block as { type?: unknown } | null)?.type === "toolCall").length };
        // A call that broke off (error, aborted) may hold a half-written tool call and does not count. Any other
        // call with a tool call counts, run or not (Pi fails a "length" call's tool calls without running them).
        if (capture.finalAssistantCall.toolCalls > 0 && summary.stopReason !== "error" && summary.stopReason !== "aborted") capture.toolCalled = true;
        const finished = assistantPartText(textFromContent(event.message.content));
        if (finished) capture.assistantMessages.push({ text: finished, brokeOff: summary.stopReason === "error" || summary.stopReason === "aborted" });
      }
      if (type === "tool_execution_end") capture.toolCalled = true;
      // fallback: the gateway's compaction wrote it with no summary, the summary having failed (#642).
      if (type === "compaction_end") capture.compactions.push({ reason: summary.compactionReason, aborted: summary.compactionAborted === true, failed: Boolean(summary.errorMessage), willRetry: summary.compactionWillRetry === true, fallback: compactionRecordOf((event as { result?: unknown }).result)?.path === "fallback" });
      if (event.type === "agent_end") {
        rememberAssistantText([...(event.messages ?? [])].reverse().find((message) => message.role === "assistant"));
      }
      return summary;
    },
  };
}

export type PiSessionPromptParts = {
  appendSystemPrompt: string[];
  promptText: string;
  diagnostics: {
    appendSystemPromptCount: number;
    promptTextChars: number;
    latestUserMessageFound: boolean;
    nonUserPromptMessagesSkipped: number;
  };
};

function labelSystemPrompt(index: number, text: string): string {
  return [`<mindstone_context index="${index}">`, text.trim(), "</mindstone_context>"].join("\n");
}

function fallbackPromptText(message: MindStoneChatRequest["messages"][number] | undefined): string {
  if (!message) return "";
  if (message.text?.trim()) return message.text.trim();
  if (typeof message.content === "string") return message.content.trim();
  return "";
}

export function buildPiSessionPromptParts(messages: MindStoneChatRequest["messages"]): PiSessionPromptParts {
  const systemMessages = messages.filter((message) => message.role === "system" && message.text?.trim());
  const latestUser = [...messages].reverse().find((message) => message.role === "user" && (message.text?.trim() || typeof message.content === "string"));
  const latestMessage = [...messages].reverse().find((message) => message.text?.trim() || typeof message.content === "string");
  const nonUserPromptMessagesSkipped = messages.filter((message) => message.role === "assistant" || message.role === "tool").length;
  const promptText = fallbackPromptText(latestUser ?? latestMessage);
  return {
    appendSystemPrompt: systemMessages.map((message, index) => labelSystemPrompt(index + 1, message.text ?? "")),
    promptText,
    diagnostics: {
      appendSystemPromptCount: systemMessages.length,
      promptTextChars: promptText.length,
      latestUserMessageFound: Boolean(latestUser),
      nonUserPromptMessagesSkipped,
    },
  };
}

/**
 * The Pi resource-loader options for a session. `noDiscoveredExtensions` (a
 * non-owner turn, #61) skips the extensions Pi would discover or be pointed
 * at, while MindStone's own pruning/compaction extensions still load.
 */
export function piSessionResourceOptions(options: PiSessionExecutorOptions): PiSessionResourceLoaderOptions {
  return {
    additionalExtensionPaths: options.additionalExtensionPaths,
    additionalSkillPaths: options.additionalSkillPaths,
    additionalPromptTemplatePaths: options.additionalPromptTemplatePaths,
    additionalThemePaths: options.additionalThemePaths,
    noExtensions: options.noExtensions || options.noDiscoveredExtensions,
    noSkills: options.noSkills,
    noPromptTemplates: options.noPromptTemplates,
    noThemes: options.noThemes,
    noContextFiles: options.noContextFiles,
    extensionFactories: [
      ...(options.extensionFactories ?? []),
      // Every turn is told which tools it has, whatever else is switched off: this adds no tool and reads nothing.
      createMindStoneToolsStatementExtension({ owner: options.ownerTurn !== false, ...(options.ownerTurn !== false && options.offTools?.length ? { off: options.offTools } : {}) }) as unknown as MindStonePiExtensionFactory,
      ...buildMindStonePiExtensionFactories({
        contextManagement: options.contextManagement,
        compaction: options.compaction,
        noExtensions: options.noExtensions,
      }),
    ],
  };
}

export class PiSessionExecutor implements MindStoneModelProvider {
  readonly id = "pi-session";
  readonly #projectRoot: string;
  readonly #agentDir: string;
  readonly #sessionDir: string;
  readonly #cwd: string;
  readonly #defaultProvider?: string;
  readonly #defaultModel?: string;
  readonly #compactionOptions?: MindStonePiCompactionConfig;
  readonly #contextManagement?: ContextManagementPolicy;
  readonly #resumeCapOptions?: MindStonePiResumeCapConfig;
  readonly #resourceOptions: PiSessionResourceLoaderOptions;
  readonly #excludeTools: string[];
  readonly #builtinTools: string[];
  readonly #projectTrusted: boolean;
  readonly #sandbox?: PiSessionSandboxOptions;
  #modules?: PiSessionModules;
  #registry?: PiRegistry;
  #runtime?: PiModelRuntime;

  constructor(options: PiSessionExecutorOptions = {}) {
    this.#projectRoot = resolve(options.projectRoot ?? projectRootFromEnv());
    this.#agentDir = resolve(options.agentDir ?? process.env.PI_CODING_AGENT_DIR ?? join(this.#projectRoot, ".runtime", "pi-agent"));
    // Enterprise endpoints never follow a redirect with their key (#126).
    guardEnterpriseEndpoints(this.#agentDir);
    this.#sessionDir = resolve(options.sessionDir ?? process.env.PI_CODING_AGENT_SESSION_DIR ?? join(this.#projectRoot, ".runtime", "pi-sessions"));
    this.#cwd = resolve(options.cwd ?? this.#projectRoot);
    this.#defaultProvider = options.defaultProvider;
    this.#defaultModel = options.defaultModel;
    this.#compactionOptions = options.compaction;
    this.#contextManagement = options.contextManagement;
    this.#resumeCapOptions = options.resumeCap;
    if (options.sandbox) {
      // Sandbox mode: only the sandbox's tools may carry built-in names; the gateway runs none itself.
      this.#sandbox = { ...options.sandbox, tools: sandboxToolNames(options.sandbox.tools) };
      this.#builtinTools = [...this.#sandbox.tools];
      this.#excludeTools = PI_BUILTIN_TOOL_NAMES.filter((name) => !this.#sandbox!.tools.includes(name));
    } else {
      this.#builtinTools = piSessionEnabledBuiltinTools(options.builtinTools);
      this.#excludeTools = piSessionExcludedBuiltinTools(options.builtinTools);
    }
    this.#projectTrusted = options.trustProjectResources === true;
    this.#resourceOptions = piSessionResourceOptions(options);
  }

  async #load(): Promise<{ modules: PiSessionModules; registry: PiRegistry; runtime: PiModelRuntime }> {
    if (this.#modules && this.#registry && this.#runtime) return { modules: this.#modules, registry: this.#registry, runtime: this.#runtime };
    const modules = await loadPiSessionModules(this.#projectRoot);
    // The agent dir's own auth.json and models.json, no catalog fetches at run
    // time; sessions get this same runtime, so the model a turn resolved is the
    // one it runs with (#127).
    // Every model call (the turn, Pi's compaction, a fallback, cache warming) checked against data
    // classification's scope (#324 PR 3); off, unchanged.
    const runtime = guardModelRuntime(await modules.ModelRuntime.create({
      authPath: join(this.#agentDir, "auth.json"),
      modelsPath: join(this.#agentDir, "models.json"),
      allowModelNetwork: false,
    }));
    const registry = new modules.ModelRegistry(runtime);
    this.#modules = modules;
    this.#registry = registry;
    this.#runtime = runtime;
    return { modules, registry, runtime };
  }

  async listModels(): Promise<MindStoneModelInfo[]> {
    const { registry } = await this.#load();
    return registry.getAll().map((model) => toModelInfo(model, this.#contextManagement));
  }

  async listAvailableModels(): Promise<MindStoneModelInfo[]> {
    const { registry } = await this.#load();
    return registry.getAvailable().map((model) => toModelInfo(model, this.#contextManagement));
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
        authStatus: refusal ? { configured: false } : registry.getProviderAuthStatus(provider) as MindStoneProviderInfo["authStatus"],
        modelCount: all.filter((model) => model.provider === provider).length,
        availableModelCount: refusal ? 0 : available.filter((model) => model.provider === provider).length,
        ...(refusal ? { refused: refusal } : {}),
      };
    });
  }

  /** The model an id names in Pi's registry, without any fallback: undefined when the registry doesn't have it. */
  async #explicitPiModel(requestModelId?: string): Promise<PiModel | undefined> {
    const { registry } = await this.#load();
    const parsed = splitProviderModel(requestModelId ?? this.#defaultModel);
    const provider = parsed.provider ?? this.#defaultProvider;
    const modelId = parsed.modelId ?? this.#defaultModel;
    return provider && modelId ? registry.find(provider, modelId) : undefined;
  }

  /** Whether a turn naming this id runs on exactly that model (#638): the lookup a turn makes before any fallback. */
  async knowsModel(modelId: string): Promise<boolean> {
    return Boolean(await this.#explicitPiModel(modelId));
  }

  async #resolvePiModel(requestModelId?: string): Promise<PiModel> {
    const { registry } = await this.#load();
    const explicit = await this.#explicitPiModel(requestModelId);
    if (explicit) {
      // Provider key sources (GHSA-95v5-rhf2-g45c): a provider with a refused key or header value is not used, and says
      // so, naming the provider and the field, never the value.
      const refusal = providerKeySourceRefusal(this.#agentDir, explicit.provider, explicit.id);
      if (refusal) throw new PiSessionModelCallFailedError(refusal);
      const configured = registry.hasConfiguredAuth ? registry.hasConfiguredAuth(explicit) : registry.getAvailable().some((model) => model.provider === explicit.provider && model.id === explicit.id);
      // A provider with no usable key is said to the owner, naming the provider and the variable to set, before anything is sent.
      const missingKey = providerMissingKeyMessage(this.#agentDir, explicit.provider, explicit.id, configured);
      if (missingKey) throw new PiSessionModelCallFailedError(missingKey);
      return explicit;
    }
    // A requested id Pi doesn't know falls back to the configured default
    // before "first available", and the fallback is logged, never silent (#126 J11).
    if (requestModelId !== undefined && this.#defaultModel && requestModelId !== this.#defaultModel) {
      console.warn(`[mindstone] Pi has no model "${requestModelId}"; using the configured default ${this.#defaultModel}`);
      return this.#resolvePiModel(undefined);
    }
    // Provider key sources (GHSA-95v5-rhf2-g45c): never a refused provider's model.
    const refused = refusedKeySourceProviders(this.#agentDir);
    // Nor one whose stored key Pi would send blank.
    const available = registry.getAvailable().filter((model) => !refused.has(model.provider) && !providerMissingKeyMessage(this.#agentDir, model.provider, model.id, true));
    if (available.length > 0) {
      console.warn(`[mindstone] no configured Pi model resolved; using the first available one, ${available[0].provider}/${available[0].id}`);
      return available[0];
    }
    throw new Error("No isolated Pi model is available/configured for session-backed MindStone-Agent routing");
  }

  async compactSession(input: AgentCompactionInput): Promise<AgentCompactionResult> {
    const startedAt = input.runContext?.startedAt ?? new Date().toISOString();
    const startedMs = Date.now();
    const unavailable = (reason: string, details?: Record<string, unknown>): AgentCompactionResult => ({
      requested: false,
      available: false,
      runnerId: "pi-session",
      substrate: "pi",
      reason,
      sessionKey: input.sessionKey,
      agentId: input.agentId,
      model: input.model,
      startedAt,
      completedAt: new Date().toISOString(),
      durationMs: Math.max(0, Date.now() - startedMs),
      runId: input.runContext?.runId,
      surface: input.runContext?.surface,
      details,
    });

    let model: PiModel;
    try {
      model = await this.#resolvePiModel(input.model.id);
    } catch (error) {
      return unavailable("pi_model_unavailable_for_compaction", {
        error: error instanceof Error ? error.message : String(error),
      });
    }
    const { modules, runtime } = await this.#load();
    const sessionFile = piSessionFileForKey(this.#sessionDir, input.sessionKey);
    return withPiSessionFileLock(sessionFile, async () => {
      mkdirSync(dirname(sessionFile), { recursive: true });
      repairPiSessionFileTailIfNeeded(sessionFile);
      const sessionManager = openPiSessionManager(() => modules.SessionManager.open(sessionFile, this.#sessionDir, this.#cwd));
      const resumeCap = capPiSessionManagerOnLoad(sessionManager, resolvePiSessionResumeCapOptions(this.#resumeCapOptions));
      const settingsManager = modules.SettingsManager.create(this.#cwd, this.#agentDir, { projectTrusted: this.#projectTrusted });
      disablePiCacheWarmingUnlessSet({ settingsManager: settingsManager as PiSettingsManagerLike, agentDir: this.#agentDir });
      const resourceLoader = new modules.DefaultResourceLoader(buildPiSessionResourceLoaderOptions({
        cwd: this.#cwd,
        agentDir: this.#agentDir,
        settingsManager,
        appendSystemPrompt: [],
        options: this.#resourceOptions,
      }));
      await resourceLoader.reload();
      // After the reload: the resource loader's reload() rebuilds Pi's settings from disk, which drops
      // overrides applied before it, so routing.pi.compaction never took effect (#507).
      applyPiSessionCompactionSettings({ settingsManager: settingsManager as PiSettingsManagerLike, compaction: this.#compactionOptions, model });
      const { session } = await modules.createAgentSession({
        cwd: this.#cwd,
        agentDir: this.#agentDir,
        modelRuntime: runtime,
        model,
        sessionManager,
        settingsManager,
        resourceLoader,
        // A compaction runs no tools: in sandbox mode it gets none, so no built-in is ever the gateway's.
        excludeTools: this.#sandbox ? [...PI_BUILTIN_TOOL_NAMES] : this.#excludeTools,
        sessionStartEvent: { type: "session_start", reason: "startup" },
      });
      // The summary request carries the session's history, so its media tokens are neutralized too (#549).
      guardPiSessionProviderPayloads(session);
      boundPiKeepRecentByOverhead({ settingsManager: settingsManager as PiSettingsManagerLike, model, overheadTokens: sumOverhead(piSessionRequestOverhead(session)) });
      try {
        assertNoUnexpectedPiBuiltinTools(session as { getAllTools?(): PiToolInfoLike[] }, this.#sandbox ? [] : this.#builtinTools);
      } catch (error) {
        session.dispose();
        throw error;
      }
      let compactionFailure: string | undefined;
      // The gateway's own compact runs between turns: no turn is in progress.
      const unbindCompaction = bindMindStoneCompactionRuntime(session.sessionId, piSessionCompactionRuntime({ session, compact: modules.compact, settingsManager, sessionManager, turnStarted: () => false, onFailure: (message) => { compactionFailure = message; } }));
      const unsubscribe = session.subscribe?.((event) => {
        if (event.type !== "compaction_end") return;
        logPiCompaction(event, compactionFailure);
        compactionFailure = undefined;
      });
      const abortSession = (): void => {
        void session.abort?.().catch(() => undefined);
      };
      input.signal?.addEventListener("abort", abortSession, { once: true });
      try {
        throwIfAborted(input.signal);
        if (typeof session.compact !== "function") {
          return unavailable("pi_agent_session_compact_not_available", { sessionFile });
        }
        const result = await session.compact(input.customInstructions);
        recordPiCompactionUsage(result, model);
        throwIfAborted(input.signal);
        return {
          requested: true,
          available: true,
          runnerId: "pi-session",
          substrate: "pi",
          reason: "pi_agent_session_compact_completed",
          sessionKey: input.sessionKey,
          agentId: input.agentId,
          model: toModelInfo(model, this.#contextManagement),
          startedAt,
          completedAt: new Date().toISOString(),
          durationMs: Math.max(0, Date.now() - startedMs),
          runId: input.runContext?.runId,
          surface: input.runContext?.surface,
          details: {
            sessionFile,
            resumeCap,
            result,
          },
        };
      } catch (error) {
        if (error instanceof Error && error.name === "AbortError") throw error;
        return unavailable("pi_agent_session_compact_failed", {
          sessionFile,
          error: error instanceof Error ? error.message : String(error),
        });
      } finally {
        input.signal?.removeEventListener("abort", abortSession);
        unsubscribe?.();
        unbindCompaction();
        session.dispose();
      }
    }, { signal: input.signal });
  }

  async completeChat(request: MindStoneChatRequest): Promise<MindStoneChatResult> {
    const { modules, runtime, registry } = await this.#load();
    const model = await this.#resolvePiModel(request.model.id);
    const sessionFile = piSessionFileForKey(this.#sessionDir, request.sessionKey);
    return withPiSessionFileLock(sessionFile, async () => {
      mkdirSync(dirname(sessionFile), { recursive: true });
      repairPiSessionFileTailIfNeeded(sessionFile);
      const sessionManager = openPiSessionManager(() => modules.SessionManager.open(sessionFile, this.#sessionDir, this.#cwd));
      // Turns the client took back (a regenerated reply, an edited message) are left behind first,
      // on the session as it is on disk, before the resume cap shortens what is loaded.
      const rewind = rewindPiSession(sessionManager, request.metadata?.[PI_SESSION_REWIND_METADATA_KEY], () => openPiSessionManager(() => modules.SessionManager.open(sessionFile, this.#sessionDir, this.#cwd)));
      // Nothing has been read or sent yet: a rewind the classification decision needed, and didn't get, ends the turn here.
      if ((request.metadata?.[PI_SESSION_REWIND_METADATA_KEY] as { mustRewind?: unknown } | undefined)?.mustRewind === true && !rewind.rewound) throw new PiSessionRewindRequiredError();
      // Data classification's last check (#324 PR 2): the model Pi resolved (an unknown id falls back to
      // the default) against the conversation's level now, which a concurrent turn may have raised. A
      // refusal sends nothing; a rewind's move is in this session manager's memory only, and it is dropped.
      const classificationCheck = request.metadata?.[CLASSIFICATION_MODEL_CHECK_METADATA_KEY];
      if (typeof classificationCheck === "function") (classificationCheck as ClassificationModelCheck)({ model: `${model.provider}/${model.id}`, rewound: rewind.rewound });
      const resumeCap = capPiSessionManagerOnLoad(sessionManager, resolvePiSessionResumeCapOptions(this.#resumeCapOptions));
      const settingsManager = modules.SettingsManager.create(this.#cwd, this.#agentDir, { projectTrusted: this.#projectTrusted });
      disablePiCacheWarmingUnlessSet({ settingsManager: settingsManager as PiSettingsManagerLike, agentDir: this.#agentDir });
      const promptParts = buildPiSessionPromptParts(request.messages);
      const resourceLoader = new modules.DefaultResourceLoader(buildPiSessionResourceLoaderOptions({
        cwd: this.#cwd,
        agentDir: this.#agentDir,
        settingsManager,
        appendSystemPrompt: promptParts.appendSystemPrompt,
        options: this.#resourceOptions,
      }));
      await resourceLoader.reload();
      // After the reload: the resource loader's reload() rebuilds Pi's settings from disk, which drops
      // overrides applied before it, so routing.pi.compaction never took effect (#507).
      applyPiSessionCompactionSettings({ settingsManager: settingsManager as PiSettingsManagerLike, compaction: this.#compactionOptions, model });
      // Sandbox mode: this turn's tools, in the conversation's folder in the sandbox. A token or URL
      // that is wrong refuses the turn here; nothing runs on the gateway instead.
      const sandboxTools: PiToolDefinition[] | undefined = this.#sandbox
        // A delegated child works in its parent's folder (#304), so it sees the files the parent made.
        ? createSandboxToolDefinitions({ factories: modules.tools, sandbox: this.#sandbox, sessionKey: delegateParentSessionKey(request.sessionKey) })
        : undefined;
      // Tools the gateway adds for this turn (#177: delegate; #120: the owner's memory tools), as a function in the metadata.
      const turnToolsHolder = request.metadata?.[DELEGATE_TOOLS_METADATA_KEY];
      const turnTools = typeof turnToolsHolder === "function" ? ((turnToolsHolder as () => PiToolDefinition[])() ?? []) : [];
      const { session, modelFallbackMessage } = await modules.createAgentSession({
        cwd: this.#cwd,
        agentDir: this.#agentDir,
        modelRuntime: runtime,
        // In sliding_window mode, a reply budget equal to what the window reserved (#519 review).
        model: windowSessionModel(model, this.#contextManagement),
        sessionManager,
        settingsManager,
        resourceLoader,
        excludeTools: this.#excludeTools,
        ...(sandboxTools || turnTools.length > 0 ? { customTools: [...(sandboxTools ?? []), ...turnTools] } : {}),
        sessionStartEvent: { type: "session_start", reason: "startup" },
      });
      // The output limit each turn request sent, kept as each assistant message ends (#755).
      const sentLimits = guardPiSessionProviderPayloads(session);
      // The request's overhead is known now: Pi's keep-recent room is bounded with it too (#642).
      const requestOverhead = piSessionRequestOverhead(session);
      boundPiKeepRecentByOverhead({ settingsManager: settingsManager as PiSettingsManagerLike, model, overheadTokens: sumOverhead(requestOverhead) });
      // A gateway compaction since the last user turn (after the last turn's window-full note, or its fallback, or by
      // Pi's check before this prompt) left messages out: this turn says what they set aside, once (#642).
      const branchNow = (): MindStonePiBranchEntry[] => {
        try {
          return (sessionManager as { getBranch?(): MindStonePiBranchEntry[] }).getBranch?.() ?? [];
        } catch {
          return [];
        }
      };
      try {
        if (sandboxTools) assertSandboxTools(session as Parameters<typeof assertSandboxTools>[0], [...sandboxTools, ...turnTools], PI_BUILTIN_TOOL_NAMES);
        else assertNoUnexpectedPiBuiltinTools(session as { getAllTools?(): PiToolInfoLike[] }, this.#builtinTools);
      } catch (error) {
        session.dispose();
        throw error;
      }

      const { capture, record } = createPiSessionEventCapture();
      // The gateway's compaction handler (#642) runs with this session's stream, auth and settings; a failed summary's
      // message reaches only the log line below. A request the handler found over the window is answered with a note.
      let compactionFailure: string | undefined;
      let requestTooLarge: { tokens: number; window: number } | undefined;
      let runStarted = false;
      // The last model call's message: a call that stopped at the window with nothing written is answered with a note.
      let lastAssistant: { usage?: { input?: unknown; output?: unknown; cacheRead?: unknown }; content?: unknown } | undefined;
      // What the sliding window left out of this turn's model calls (#510), for its transcript event: reported through
      // this session's binding, so a turn in another session never adds to it.
      const windowCuts: MindStoneWindowCutReport[] = [];
      const unbindCompaction = bindMindStoneCompactionRuntime(session.sessionId, { ...piSessionCompactionRuntime({ session, compact: modules.compact, settingsManager, sessionManager, turnStarted: () => runStarted, onFailure: (message) => { compactionFailure = message; }, onRequestTooLarge: (size, reason) => { requestTooLarge = size; console.warn(piRequestTooLargeLogLine(size, reason)); } }), windowCut: (report) => { windowCuts.push(report); } });
      // Set when the turn's message is handed to the session. Pi then adds it to the session file, unless an
      // extension takes the text first (a command, an input handler): then nothing is added and the model is not asked.
      let modelAsked = false;
      const onEvent = piSessionEventCallbackFromMetadata(request.metadata);
      // The tools this session offers: only their names are recorded; a call to any other name (a model's
      // invention, which can carry text) is recorded as unknown_tool (#323 review).
      const usageClock = { roundStartedAt: Date.now(), knownTools: new Set(((session as { getAllTools?(): PiToolInfoLike[] }).getAllTools?.() ?? []).map((tool) => tool.name)) };
      // Set when this turn cancelled a quota refusal's retry (#582, below): the turn's reply is then read only from
      // what this turn wrote, never from the session (see where `text` is read).
      let quotaRetryCancelled = false;
      const unsubscribe = session.subscribe?.((event) => {
        const summary = record(event);
        if (event.type === "agent_start") runStarted = true;
        if (event.type === "message_end" && event.message?.role === "assistant") {
          lastAssistant = event.message as { usage?: { input?: unknown; output?: unknown; cacheRead?: unknown }; content?: unknown };
          sentLimits.messageEnded();
        }
        if (event.type === "compaction_end") {
          logPiCompaction(event, compactionFailure);
          compactionFailure = undefined;
          requestTooLarge = piRequestTooLargeOf(event) ?? requestTooLarge;
        }
        // A provider quota refusal is never retried (#582): the account is out of quota, so every retry is refused the
        // same way, and the sender waits for nothing. Pi retries a failed model call by itself, and 429 is one of the
        // statuses it retries, so the wait before its next attempt is cancelled here.
        //
        // It is cancelled one microtask later, not now: Pi emits `auto_retry_start` BEFORE it creates the controller
        // that wait is aborted with, so `abortRetry()` in this listener would find no wait to cancel (see
        // vendor/pi/packages/coding-agent/src/core/agent-session.ts, `_prepareRetry`: `_emit({ type:
        // "auto_retry_start", ... })`, then `this._retryAbortController = new AbortController()`). One microtask later
        // that controller exists and the sleep is aborted, so the turn ends on the refusal it already had.
        if (event.type === "auto_retry_start" && typeof event.errorMessage === "string" && providerQuotaKind(event.errorMessage) !== undefined) {
          quotaRetryCancelled = true;
          queueMicrotask(() => { session.abortRetry?.(); });
        }
        // The usage ledger (#323): each model call the session makes (a reply, a tool round, a compaction).
        recordPiSessionUsageEvent(event, model, usageClock);
        // "Asked <agent>" only when this turn offers delegate and may name that agent; otherwise the call
        // asks no one (#177 review), and the line says what any other call would.
        if (summary.toolNote) {
          const named = (event as { args?: { agent?: unknown } }).args?.agent;
          const offered = turnTools.find((tool) => tool.name === DELEGATE_TOOL_NAME) as { delegateAgents?: readonly string[] } | undefined;
          if (typeof named !== "string" || !offered?.delegateAgents?.includes(named.trim())) summary.toolNote = undefined;
        }
        onEvent?.({ summary, textDelta: textDeltaFromAssistantStreamEvent(event.assistantMessageEvent) });
      });
      const abortSession = (): void => {
        void session.abort?.().catch(() => undefined);
      };
      request.signal?.addEventListener("abort", abortSession, { once: true });

      try {
        throwIfAborted(request.signal);
        // The message's images (#228): given to a model that reads them, else described by the vision
        // model, else a note that says they can't be seen and where a vision model is set.
        const imagesRequest = turnImagesRequestFromMetadata(request.metadata);
        const turn = await prepareTurnImages({
          text: promptParts.promptText || request.transcriptEntries.at(-1)?.text || "",
          request: imagesRequest,
          modelReadsImages: modelReadsImages(model),
          // The session prepares an image it is given; a vision model's call is prepared here the same way.
          describe: visionModelDescriber({ runtime: runtime as never, registry, visionModel: imagesRequest?.visionModel, signal: request.signal, refusal: (provider) => providerKeySourceRefusal(this.#agentDir, provider), ...(imagesRequest?.visionModel ? { processImage: await loadPiImageProcessor(this.#projectRoot) } : {}) }),
        });
        throwIfAborted(request.signal);
        // What the session holds before this turn: a compaction Pi's check before the prompt writes comes after it.
        const branchBefore = branchNow().length;
        modelAsked = true;
        // The text is what a person wrote in a chat client or a channel, never a command for the
        // runtime: a leading "/" must not run an extension's command, nor be replaced by a prompt
        // template or a skill of that name (#51).
        await session.prompt(turn.text, { source: "rpc", expandPromptTemplates: false, ...(turn.images.length > 0 ? { images: turn.images } : {}) });
        throwIfAborted(request.signal);
        const allText = request.metadata?.[PI_SESSION_ALL_TEXT_METADATA_KEY] === true ? piSessionAllText(capture) : undefined;
        // After a quota refusal's retry was cancelled, the reply is only what this turn wrote: Pi omits the refused
        // attempt from the messages the session projects when it prepares the retry (agent-session.ts, `_prepareRetry`,
        // `_omitRecoveryAttempt`), so the
        // session's last assistant message is the PREVIOUS turn's reply, and reading it would answer this turn with
        // that one again. A turn that wrote nothing then fails on the refusal it had, as the first turn does.
        const modelText = allText ?? piSessionFinalText(capture, quotaRetryCancelled ? undefined : (session.messages ?? session.state?.messages), {
          finalOnly: request.metadata?.[PI_SESSION_FINAL_TEXT_ONLY_METADATA_KEY] === true,
        });
        // The turn's own request, kept whole, is over the model's window (#642): its last call ended without an answer,
        // so the reply says so, how big the request is and what to do, instead of a cut-off reply or none.
        const finalStop = capture.finalAssistantCall?.stopReason;
        // No turn ends silent (#642): one rule (piWindowFullTurn) says whether the turn ended because the model's window
        // was full, whatever form the provider gave it; the note, the gateway's compaction after it and the log use it.
        const count = (value: unknown): number => (typeof value === "number" && Number.isFinite(value) ? value : 0);
        const window = count((model as { contextWindow?: unknown }).contextWindow);
        const promptCount = count(lastAssistant?.usage?.input) + count(lastAssistant?.usage?.cacheRead);
        // The last call's reply budget (#755): the limit its request sent, against the session model's maxTokens (what
        // the session was created with above, and what Pi cuts down to fit the window).
        const windowFull = piWindowFullTurn(lastAssistant, window, modules.isContextOverflow, { sent: sentLimits.inForce(), asked: count(windowSessionModel(model, this.#contextManagement).maxTokens) });
        const manager = sessionManager as { getBranch?(): MindStonePiBranchEntry[]; appendCompaction?(summary: string, firstKeptEntryId: string | null, tokensBefore: number, details: unknown, fromHook: boolean): string };
        const windowFullOutcome = (): ReturnType<typeof windowFullCompaction> | undefined => {
          try {
            return windowFullCompaction({ branch: manager.getBranch?.() ?? [], window, promptTokens: promptCount, overhead: requestOverhead });
          } catch {
            return undefined;
          }
        };
        // Every gateway compaction since the previous turn's request, up to this turn's, said together in one sentence:
        // those written at the end of the previous turn and those Pi's check before the prompt wrote (no later turn would
        // read them) (#642).
        const setAside = turnSetAside(branchNow(), branchBefore);
        let text = modelText;
        if (requestTooLarge && finalStop !== "stop" && finalStop !== "toolUse") {
          // The message alone is over the window: it keeps its own note, and nothing is compacted (nothing loops). When
          // the instructions and tools alone leave no room, that is the note instead.
          const outcome = windowFullOutcome();
          if (outcome && "skipped" in outcome && outcome.skipped === "overhead_over_window") {
            text = piWindowFullReply("overhead", { tokens: requestTooLarge.tokens, window, overheadTokens: outcome.overheadTokens, reserve: outcome.reserveTokens });
            console.warn(piMuteTurnLogLine({ tokens: requestTooLarge.tokens, window }, "overhead"));
            console.warn(piWindowFullCompactionLogLine(outcome));
          } else {
            text = piRequestTooLargeReply(requestTooLarge);
          }
        } else if (windowFull) {
          // The gateway compacts once after this note, with no model call, so the next turn has room (windowFullCompaction).
          const outcome = windowFullOutcome();
          const estimated = outcome ? ("skipped" in outcome ? outcome.promptTokens : outcome.compaction.tokensBefore) : 0;
          // No count for this request: what is said is a floor, at least the window (never 0, even unread).
          const floor = promptCount === 0;
          const size = { tokens: floor ? Math.max(estimated, window) : promptCount, window, floor, overheadTokens: outcome && "skipped" in outcome ? outcome.overheadTokens : undefined, reserve: outcome && "skipped" in outcome ? outcome.reserveTokens : undefined, requestSetAside: outcome && "compaction" in outcome ? outcome.compaction.details.mindstone.windowFull?.lastRequestSetAside === true : true };
          let note: PiWindowFullNote = outcome && "skipped" in outcome && outcome.skipped === "overhead_over_window" ? "overhead" : "no_room";
          if (outcome && "compaction" in outcome) {
            try {
              // Appended as Pi's own compactions are (one new line; nothing earlier in the file is rewritten).
              const { summary, firstKeptEntryId, tokensBefore, details } = outcome.compaction;
              manager.appendCompaction?.(summary, firstKeptEntryId, tokensBefore, details, true);
              note = details.mindstone.windowFull?.ownTurnOnly ? "own_turn" : "made_room";
            } catch {
              note = "no_room";
            }
          }
          text = piWindowFullReply(note, size);
          console.warn(piMuteTurnLogLine(size, note, windowFull));
          if (outcome && "compaction" in outcome && note !== "no_room") console.warn(piWindowFullCompactionLogLine(outcome));
          else if (outcome && "compaction" in outcome) console.warn("[mindstone] [compaction] window_full: the gateway's compaction after the note could not be written");
          else if (outcome) console.warn(piWindowFullCompactionLogLine(outcome));
        }
        if (setAside !== undefined && text.trim()) text = `${piSetAsideSentence(setAside)}\n\n${text}`;
        // Data classification stopped the last call (a payload, a fallback, a compaction): the turn ends
        // as refused, whatever text earlier rounds wrote, so the gateway says why and records it (#324 PR 3).
        const stoppedByClassification = piSessionFinalModelError(capture);
        if (stoppedByClassification?.includes(CLASSIFICATION_REFUSAL_MARKER)) throw new PiSessionModelCallFailedError(stoppedByClassification);
        // No text, and the last model call ended in an error (the provider refused, was down, named a
        // model that is gone): the turn failed. It is said as a failure, not handed back as an empty
        // reply that would be stored and shown as if the model had answered with nothing (#147).
        if (!text.trim()) {
          const failed = piSessionFinalModelError(capture);
          if (failed !== undefined) throw new PiSessionModelCallFailedError(failed);
          // The same when the turn called no tool and its last model call ended normally with no text
          // (#260): the model gave no answer. Thinking alone is not an answer: it is not text. A turn
          // that called a tool (its only output a tool call) keeps its empty reply, as before.
          if (piSessionFinishedWithoutToolCall(capture)) throw new PiSessionModelNoTextError(capture.finalAssistantCall?.stopReason);
        }
        // Turns were taken back for this one. It stands only if it was answered: a reply with no text
        // (the model call failed) leaves the client holding the old reply, so the session goes back to it.
        if (text.trim()) rewind.settle();
        return {
          role: "assistant",
          text,
          model: toModelInfo(model, this.#contextManagement),
          raw: {
            sessionId: session.sessionId,
            sessionFile,
            modelFallbackMessage,
            // The last model call's stop reason ("length" for a reply cut at the limit): #448 never repairs such a reply.
            ...(capture.finalAssistantCall?.stopReason ? { stopReason: capture.finalAssistantCall.stopReason } : {}),
            piSession: {
              prompt: promptParts.diagnostics,
              resumeCap,
              ...(rewind.rewound ? { rewind: { droppedUserTurns: rewind.droppedUserTurns } } : {}),
              eventCounts: capture.eventCounts,
              events: capture.events,
              // What was done to what the model was sent this turn (#510): the sliding window's cuts, one per
              // request it cut (a retried call is a request of its own), and Pi's compactions.
              contextPruned: windowCuts.slice(),
              compactions: capture.compactions.slice(),
              assistantTexts: capture.assistantTexts,
              // How the turn's last model call ended (#551): when it broke off, what the turn wrote before
              // it is not a finished answer. Said on the result once, so a JSON answer and a streamed one
              // can't disagree about the same turn.
              lastCallBrokeOff: piSessionLastCallBrokeOff(capture),
            },
          },
        };
      } catch (error) {
        // A turn that throws keeps its context report with the error (#510).
        if (error !== null && typeof error === "object") turnContextOfError.set(error, { contextPruned: windowCuts.slice(), compactions: capture.compactions.slice() });
        throw error;
      } finally {
        request.signal?.removeEventListener("abort", abortSession);
        unsubscribe?.();
        unbindCompaction();
        session.dispose();
        // A stopped turn whose caller had shown some of the reply: that text stays, as the model's
        // message, and the turn stands as answered with it.
        const stoppedReplyOf = request.metadata?.[PI_SESSION_STOPPED_REPLY_METADATA_KEY];
        let stopped: PiSessionStoppedReply | undefined;
        if (request.signal?.aborted && typeof stoppedReplyOf === "function") {
          try {
            const told = stoppedReplyOf() as Partial<PiSessionStoppedReply> | undefined;
            if (told && typeof told.cutCallText === "string" && typeof told.anyShown === "boolean") stopped = { cutCallText: told.cutCallText, anyShown: told.anyShown };
          } catch {
            stopped = undefined;
          }
        }
        if (stopped?.cutCallText.trim()) {
          let kept = false;
          try {
            kept = keepStoppedPiSessionReply(openPiSessionManager(() => modules.SessionManager.open(sessionFile, this.#sessionDir, this.#cwd)), stopped.cutCallText);
          } catch {
            kept = false;
          }
          if (!kept) console.warn("[mindstone] [chat] a stopped reply could not be kept in the session; the model will not be sent it");
        }
        // A stopped turn of which something was shown stands: the client holds a reply for it. Otherwise,
        // not answered (no text, an error, a stop before anything was shown): what was taken back for this
        // turn is put back, once the session has written all it will.
        if (stopped?.anyShown) rewind.settle();
        else rewind.undo();
        if (modelAsked) rewind.asked();
      }
    }, { signal: request.signal });
  }
}

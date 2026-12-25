import { randomUUID } from "node:crypto";
import { AgentPathsError, defaultAgentPaths, tryPathsForAgent } from "../paths/agent.js";
import type { MindStoneRuntimePaths } from "../paths/runtime.js";
import { buildPromptWindow } from "../context/index.js";
import type { MindStoneConfig } from "../config/index.js";
import { loadMindStoneIdentity } from "../identity/index.js";
import {
  createMemoryEmbeddingProvider,
  createSqliteMemoryRecallProvider,
  discoverFileMemoryDocuments,
  isAutoRecallEnabled,
  selectMemoryRecallProvider,
  sharedQueryEmbedder,
} from "../memory/index.js";
import { createKnowledgebaseRecallProvider, knowledgebasesForTurn, unknownKnowledgebaseIds } from "../knowledgebase/index.js";
import { providerDiagnosticsFromChatResult, type MindStoneModelInfo, type MindStoneModelProvider } from "../provider/index.js";
import { handoffSessionKey, readCurrentHandoff } from "../lifecycle/index.js";
import {
  classificationNoticeText,
  classificationPolicyFor,
  classificationResponseField,
  classifyTurn,
  labelEntry,
  noticeSurfaceOf,
  recordTurnClassification,
  withConversationClassificationLock,
  classificationModelCheck,
  ClassificationModelCheckError,
  dropConversationRaise,
  CLASSIFICATION_MODEL_CHECK_METADATA_KEY,
  maxLevel,
  raiseConversationLevel,
  readConversationSidecar,
  sidecarLevel,
  withClassificationScope,
  isClassificationRefusal,
  type ClassificationCallScope,
  type PreflightOutcome,
} from "../classification/index.js";
import { estimatePromptTokens } from "../context/index.js";
import { runMindStoneRoute } from "../routing/run.js";
import {
  loadRoutePersonaContextById,
  personaProposalInstructions,
  personaComponentCatalogFromConfig,
  decisionForAnsweringPersona,
  personaComponentsSummary,
  personaKnowledgebasesDir,
  privateKnowledgebasesAllowed,
  resolveRoutePersonaContext,
  resolveTurnComponents,
} from "../persona/index.js";
import { runMindStoneWorkflow } from "../workflow/index.js";
import {
  createProviderRouteAgentRunner,
  sanitizeRunnerStreamSubstrateEventPayload,
  type AgentRunResult,
  type AgentRunStreamEvent,
  type AgentRunner,
} from "../runner/index.js";
import {
  appendTranscriptEntry,
  readTranscriptEntries,
  type TranscriptEntry,
  type TranscriptSource,
} from "../transcript/index.js";
import { applyActionProposalDiscipline, lastPersonaProposalFeedback, lastSkillProposalFeedback } from "../channels/approval.js";
import { AGENT_RENAME_PROPOSAL_INSTRUCTIONS, agentRenameTarget } from "../channels/agent-rename.js";
import { skillsDirFromConfig } from "../skills/artifacts.js";
import { skillsListAvailable } from "../skills/prompt.js";
import { recordMindStoneSkillsFullForm } from "../skills/usage.js";

let terminalUsageWarned = false;
/**
 * A terminal turn (`mindstone chat`, the TUI, App Engine from the CLI) carries skills in full, so nothing it uses is
 * loaded and counted (#462): it records that, in the skills directory it read them from, so the Skills page treats
 * the next 30 days as unknown and suggests nothing. The same marker, helper and hourly limit as the gateway's
 * full-form turns. A write that fails is said once, on stderr: the gateway can't see it.
 */
function recordTerminalSkillsFullForm(skillsDir: string): void {
  if (recordMindStoneSkillsFullForm(skillsDir) || terminalUsageWarned) return;
  terminalUsageWarned = true;
  console.warn(`[mindstone] couldn't record that this chat had skills in its prompt (${skillsDir}/.usage): until it can, the Skills page may suggest turning off a skill only used here`);
}

export type MindStoneRunnerStreamTranscriptOptions = {
  persistTranscriptEvents?: boolean;
  eventTypes?: AgentRunStreamEvent["type"][];
  maxEvents?: number;
};

export type MindStoneChatTurnInput = {
  agentId: string;
  sessionKey: string;
  message: string;
  config?: MindStoneConfig;
  configPath?: string;
  provider: MindStoneModelProvider;
  model: MindStoneModelInfo;
  runner?: AgentRunner;
  source?: TranscriptSource;
  metadata?: Record<string, unknown>;
  runnerStream?: MindStoneRunnerStreamTranscriptOptions;
  onRunnerStreamEvent?: (event: AgentRunStreamEvent) => void;
  signal?: AbortSignal;
  /** App Engine / Agent Mesh scope — stamped on transcript entries and enforced on memory recall. */
  scope?: Record<string, string>;
  /**
   * False for a turn that isn't the owner's (an app-, tenant- or user-scoped
   * App Engine run, #70): no USER.md, memory index, owner-only invariants or
   * handoff. Scoped recall is unaffected. Defaults to true.
   */
  ownerContext?: boolean;
  /**
   * The line the reply ends with when the turn put something up for approval
   * (`applyActionProposalDiscipline`'s `approvalsNote`): the caller's surface
   * says where to decide it. Used only on an owner turn; none by default.
   */
  approvalsNote?: string;
  /** Recall filter override when the memory scope is broader than the full run scope (defaults to `scope`). */
  recallScope?: Record<string, string>;
  /** Deterministic request-level routing: forced persona wins over workflow decisions and config rules; forced workflow bypasses selection. */
  route?: { personaId?: string; workflowId?: string };
};

export type MindStoneChatTurnResult = {
  ok: true;
  runId: string;
  sessionKey: string;
  agentId: string;
  provider: string;
  model: string;
  userEntry: TranscriptEntry;
  assistantEntry: TranscriptEntry;
  events: TranscriptEntry[];
  identityContext?: Awaited<ReturnType<typeof runMindStoneRoute>>["identityContext"];
  personaContext?: Awaited<ReturnType<typeof runMindStoneRoute>>["personaContext"];
  workflow?: { workflowId: string; reason: string; failed: boolean; decision?: { workflowId: string; stepId: string; personaId?: string; skills: string[]; knowledgebases: string[] } };
  promptWindow: {
    mode: string;
    pruned: boolean;
    tokensBefore: number;
    tokensAfter: number;
    promptEntries: number;
    prunedEntries: number;
    autoCompact?: Awaited<ReturnType<typeof runMindStoneRoute>>["promptWindow"]["autoCompactEvent"];
  };
  handoffReplay?: {
    path: string;
    sha256: string;
    updatedAt?: string;
    tokenEstimate: number;
  };
  memoryRecall?: {
    query: string;
    hitCount: number;
    promptTokens: number;
    hits: Array<{ id: string; title?: string; score: number }>;
    rejectedCount?: number;
  };
  runner: Awaited<ReturnType<AgentRunner["run"]>>["runner"];
  runnerStream?: {
    eventCount: number;
    persistedEventCount: number;
  };
  /**
   * Data classification's decision for the turn (#324 PR 2), only when classification is on. On a
   * refusal no model was asked, and `assistantEntry` is the gateway-written refusal event.
   */
  classification?: ReturnType<typeof classificationResponseField>;
};

function numberFromMetadata(metadata: Record<string, unknown> | undefined, key: string): number | undefined {
  const value = metadata?.[key];
  return typeof value === "number" && Number.isFinite(value) && value > 0 ? value : undefined;
}

/**
 * "mindstone/<agentId>" names an agent (the Console sends "mindstone/default"),
 * not a model, when <agentId> is a known agent: "default", the routing default
 * agent, or a configured one. Any other "mindstone/..." id is a model id (the
 * mock provider's ids look like that).
 */
export function isAgentModelAlias(id: string, config?: MindStoneConfig): boolean {
  const match = /^mindstone\/([A-Za-z0-9_.-]+)$/.exec(id);
  if (!match) return false;
  const agentId = match[1];
  return agentId === "default" || agentId === config?.routing?.defaultAgentId || Boolean(config?.agents && Object.prototype.hasOwnProperty.call(config.agents, agentId));
}

/**
 * The model id an agent's turn runs on, the same everywhere (gateway, CLI,
 * TUI) (#126 J11, #118):
 * - a model the caller names, unless it is an agent alias, which means "this
 *   agent's model" (the Console's "mindstone/default" once reached Pi as an
 *   unknown model and fell through to the first available one);
 * - then the agent's own defaultModel, then the install's routing.defaultModel.
 *   An alias as the agent's model is a placeholder (init-runtime writes
 *   "mindstone/default" there), not a choice.
 * Callers pass `requested` only for the owner: a non-owner can't choose.
 */
export function resolveAgentModelId(input: { config?: MindStoneConfig; agentId: string; requested?: string }): string {
  const requested = input.requested && !isAgentModelAlias(input.requested, input.config) ? input.requested : undefined;
  const agent = input.config?.agents?.[input.agentId];
  const agentModel = agent?.defaultModel && !isAgentModelAlias(agent.defaultModel, input.config) ? agent.defaultModel : undefined;
  return requested ?? agentModel ?? input.config?.routing?.defaultModel ?? agent?.defaultModel ?? `mindstone/${input.agentId}`;
}

export function resolveMindStoneChatModel(input: {
  config?: MindStoneConfig;
  agentId: string;
  routingMode: "placeholder" | "mock" | "pi" | "pi-session";
  metadata?: Record<string, unknown>;
}): MindStoneModelInfo {
  const agent = input.config?.agents?.[input.agentId];
  return {
    id: resolveAgentModelId({ config: input.config, agentId: input.agentId, requested: typeof input.metadata?.model === "string" ? input.metadata.model : undefined }),
    provider: input.routingMode,
    contextWindowTokens: numberFromMetadata(input.metadata, "contextWindowTokens") ?? agent?.contextWindowTokens ?? 128_000,
  };
}

function reservedPromptTokens(metadata?: Record<string, unknown>): number {
  return numberFromMetadata(metadata, "reservedTokens") ?? 0;
}

function hasReplayedHandoff(entries: TranscriptEntry[], sha256: string): boolean {
  return entries.some((entry) => {
    if (entry.metadata?.event !== "handoff_replayed") return false;
    const handoff = entry.metadata.handoff;
    return typeof handoff === "object" && handoff !== null && (handoff as Record<string, unknown>).sha256 === sha256;
  });
}

/**
 * A seed value on one line, so what the user typed can't start a heading,
 * setext underline or fence of its own inside the prompt, or open a comment.
 */
function seedValue(value: string | undefined): string | undefined {
  const line = value?.replace(/\s*[\r\n\u2028\u2029]+\s*/g, " ").trim();
  return line ? line.replace(/<!--/g, "<\\!--") : undefined;
}

/**
 * The first-activation identity-formation prompt for an owner's first turn,
 * or undefined when onboarding hasn't run or this session is past its first
 * turn. The gateway's chat-completions route uses it too (#102).
 */
export function buildIdentityFormationPrompt(input: {
  agentId: string;
  entries: TranscriptEntry[];
  config?: MindStoneConfig;
  /**
   * The name the agent was given on the Agents page (#534), read from its forming IDENTITY.md (core's
   * formingIdentityName). With it, the prompt seeds that name and the agent's purpose in place of the onboarding
   * naming seeds, states the name as fixed, and never invites a new one.
   */
  givenName?: string;
  /** The agent's purpose (`agents.<id>.description`), seeded with `givenName`. */
  purpose?: string;
}): { enabled: boolean; promptText: string; mode?: string } | undefined {
  const onboarding = input.config?.onboarding;
  if (!onboarding) return undefined;
  if (input.entries.some((entry) => entry.metadata?.event === "identity_formation_prompted")) return undefined;
  if (input.entries.some((entry) => entry.role === "assistant")) return undefined;
  const userTurns = input.entries.filter((entry) => entry.role === "user").length;
  if (userTurns > 1) return undefined;

  const profile = seedValue(onboarding.profile?.label) ?? input.config?.agents?.[input.agentId]?.profileId ?? "MindStone agent";
  const projectContext = seedValue(onboarding.preferences?.projectContext);
  const mode = onboarding.identity?.mode ?? "defer";
  const givenName = seedValue(input.givenName);
  // A name given on the Agents page replaces the onboarding naming seeds, which were written for the first agent.
  const candidateName = givenName ? undefined : seedValue(onboarding.identity?.candidateName);
  const identityDirection = givenName ? undefined : seedValue(onboarding.identity?.identityDirection);
  const namingNotes = givenName ? undefined : seedValue(onboarding.identity?.namingNotes);
  const purpose = givenName ? seedValue(input.purpose) : undefined;

  const seedLines = [
    `- Agent id: ${input.agentId}`,
    givenName ? `- Name (fixed, given by the owner): ${givenName}` : undefined,
    purpose ? `- Purpose: ${purpose}` : undefined,
    `- Base profile: ${profile}`,
    `- Identity emergence mode: ${mode}`,
    projectContext ? `- User/project context: ${projectContext}` : undefined,
    candidateName ? `- Candidate name seed: ${candidateName}` : undefined,
    identityDirection ? `- Identity direction seed: ${identityDirection}` : undefined,
    namingNotes ? `- Naming notes: ${namingNotes}` : undefined,
  ].filter((line): line is string => Boolean(line));
  const namingLines = givenName
    ? [`- Your name is ${givenName}. It is fixed: do not offer other names or ask the user to name you. If the user gives you a new name, propose it as a name change.`]
    : [
      "- Also ask about naming/voice naturally, but do not make naming the center of the response.",
      "- If the onboarding seed already gives enough signal, you may offer 1–3 tentative candidate names, but do not treat any name as final until the user approves it.",
      "- If there is a candidate name seed, treat it as a seed, not final, unless the user clearly approved it.",
      "- When the user gives you a name, propose it as a name change (the name proposal format is in your instructions).",
    ];

  return {
    enabled: true,
    mode,
    promptText: [
      "# MindStone first-activation identity formation",
      "",
      "This is the owner's first conversation with you since setup.",
      "",
      "You are not merely a provider model answering as ChatGPT/Claude/Gemini. You are the configured MindStone agent: a capable, friendly assistant, ready to help and to get to know the user.",
      "Speak as a finished assistant. Do not describe your setup or your identity as new, unfinished or blank, and do not mention setup steps or this instruction.",
      "",
      "## Onboarding seed",
      seedLines.join("\n"),
      "",
      "## Required behavior for this first response",
      "- First answer what the user actually said, directly and helpfully.",
      "- Focus primarily on learning about the human, not naming yourself.",
      // A bare "Hi!" got "Yes, absolutely." and the whole list, as if the user had asked to be interviewed.
      "- If the user only greeted you, greet them back naturally and keep the invitation light: one or two of the questions below in a sentence, not the list.",
      "- Then invite them in, starting from this concrete shape (fit its opening line to what they said) unless the user's first message clearly calls for a different ordering:",
      "",
      "  If I’m going to be useful as your MindStone companion, I should understand you — not just your tasks.",
      "",
      "  A few good starting points:",
      "",
      "  1. What should I call you?",
      "  2. What are the main areas of your life/work you want help managing?",
      "  3. What kind of coding, systems, creative, research, or operational work do you do?",
      "  4. Are you running a business now, building one, advising one, or using this mostly personally?",
      "  5. How do you like support: direct and practical, reflective, strategic, casual, or a mix?",
      "  6. Anything I should not do — boundaries, annoyances, privacy concerns, approval rules?",
      "  7. What would make me feel genuinely helpful to you day-to-day?",
      "",
      ...namingLines,
      "- If the user asks your name or you are continuing after a provider-identity mistake, explicitly correct course: you should answer as the MindStone companion, not default to the underlying model identity.",
      "- Make clear that after the user answers, you'll put a working persona up for their approval (the persona proposal format is in your instructions). A persona never carries your name: a name is proposed as a name change, on its own.",
      "- Do not write or claim to have written IDENTITY.md, USER.md, memory, or config. Durable identity changes require explicit user approval in a later step.",
      "- Keep the response warm, direct, and not corporate. This is a conversation, not a performance.",
    ].join("\n"),
  };
}

const RUNNER_STREAM_EVENT_TYPES: AgentRunStreamEvent["type"][] = [
  "run_started",
  "route_planned",
  "text_delta",
  "substrate_event",
  "run_completed",
  "run_failed",
];

function normalizeRunnerStreamEventTypes(values: readonly string[] | undefined): AgentRunStreamEvent["type"][] {
  if (!values?.length) return ["substrate_event"];
  const known = new Set<string>(RUNNER_STREAM_EVENT_TYPES);
  const normalized = values.filter((value): value is AgentRunStreamEvent["type"] => known.has(value));
  return normalized.length ? normalized : ["substrate_event"];
}

function resolveRunnerStreamOptions(input: MindStoneChatTurnInput): Required<MindStoneRunnerStreamTranscriptOptions> {
  const configured = input.runnerStream ?? input.config?.observability?.runnerStream;
  return {
    persistTranscriptEvents: configured?.persistTranscriptEvents === true,
    eventTypes: normalizeRunnerStreamEventTypes(configured?.eventTypes),
    maxEvents: Math.max(0, Math.floor(configured?.maxEvents ?? 50)),
  };
}

async function runAgentRunner(input: {
  runner: AgentRunner;
  runInput: Parameters<AgentRunner["run"]>[0];
  streamOptions: Required<MindStoneRunnerStreamTranscriptOptions>;
  onRunnerStreamEvent?: (event: AgentRunStreamEvent) => void;
}): Promise<{ route: AgentRunResult; streamEvents: AgentRunStreamEvent[] }> {
  const shouldStream = input.streamOptions.persistTranscriptEvents || Boolean(input.onRunnerStreamEvent);
  if (!shouldStream) {
    return { route: await input.runner.run(input.runInput), streamEvents: [] };
  }
  const streamEvents: AgentRunStreamEvent[] = [];
  let route: AgentRunResult | undefined;
  for await (const event of input.runner.stream(input.runInput)) {
    streamEvents.push(event);
    input.onRunnerStreamEvent?.(event);
    if (event.type === "run_completed") route = event.result;
  }
  if (!route) throw new Error("AgentRunner stream completed without run_completed event");
  return { route, streamEvents };
}

function runnerStreamEventText(event: AgentRunStreamEvent): string {
  if (event.type === "substrate_event") return `Runner ${event.runnerId} emitted ${event.substrate} substrate event.`;
  if (event.type === "text_delta") return `Runner ${event.runnerId} emitted streamed text delta (${event.text.length} chars).`;
  if (event.type === "run_started") return `Runner ${event.runnerId} started.`;
  if (event.type === "run_completed") return `Runner ${event.runnerId} completed.`;
  if (event.type === "run_failed") return `Runner ${event.runnerId} failed: ${event.error.message}`;
  return `Runner ${event.runnerId} planned route.`;
}

function runnerStreamEventMetadata(event: AgentRunStreamEvent): Record<string, unknown> {
  const base = {
    event: "runner_stream_event",
    streamType: event.type,
    sequence: event.sequence,
    runnerId: event.runnerId,
    sourceTimestamp: event.timestamp,
    surface: event.surface,
    streamMetadata: event.metadata,
  };
  if (event.type === "substrate_event") {
    return { ...base, substrate: event.substrate, payload: sanitizeRunnerStreamSubstrateEventPayload(event.event) };
  }
  if (event.type === "text_delta") {
    return { ...base, textChars: event.text.length };
  }
  if (event.type === "run_failed") {
    return { ...base, error: event.error };
  }
  if (event.type === "run_started") {
    return { ...base, input: event.input };
  }
  if (event.type === "route_planned") {
    return {
      ...base,
      plan: {
        agentId: event.plan.agentId,
        sessionKey: event.plan.sessionKey,
        model: event.plan.model,
        promptEntries: event.plan.promptWindow.promptEntries.length,
        prunedEntries: event.plan.promptWindow.prunedEntries.length,
      },
    };
  }
  return base;
}

function appendRunnerStreamTranscriptEvents(input: {
  paths: MindStoneRuntimePaths;
  sessionKey: string;
  agentId: string;
  runId: string;
  source?: TranscriptSource;
  streamEvents: AgentRunStreamEvent[];
  streamOptions: Required<MindStoneRunnerStreamTranscriptOptions>;
}): TranscriptEntry[] {
  if (!input.streamOptions.persistTranscriptEvents || input.streamOptions.maxEvents <= 0) return [];
  const selectedTypes = new Set(input.streamOptions.eventTypes);
  const selected = input.streamEvents
    .filter((event) => selectedTypes.has(event.type))
    .slice(0, input.streamOptions.maxEvents);
  return selected.map((event) => appendTranscriptEntry({
    sessionKey: input.sessionKey,
    agentId: input.agentId,
    role: "event",
    text: runnerStreamEventText(event),
    content: event.type === "substrate_event" ? sanitizeRunnerStreamSubstrateEventPayload(event.event) : undefined,
    runId: input.runId,
    source: input.source,
    metadata: runnerStreamEventMetadata(event),
  }, { paths: input.paths }));
}

function loadRouteIdentityContext(input: { agentId: string; config?: MindStoneConfig; configPath?: string }) {
  const agentConfig = input.config?.agents?.[input.agentId];
  if (!agentConfig || !input.configPath) return undefined;
  const loaded = loadMindStoneIdentity(input.agentId, agentConfig, input.configPath);
  if (!loaded.identity) return undefined;
  return {
    name: loaded.identity.name,
    identityMarkdown: loaded.identity.identityMarkdown,
    userMarkdown: loaded.identity.userMarkdown,
    identityPath: loaded.identityPath,
    userPath: loaded.userPath,
  };
}

function appendPromptWindowEvents(input: {
  paths: MindStoneRuntimePaths;
  sessionKey: string;
  agentId: string;
  runId: string;
  source?: TranscriptSource;
  route: Awaited<ReturnType<typeof runMindStoneRoute>>;
}): TranscriptEntry[] {
  const events: TranscriptEntry[] = [];
  if (input.route.promptWindow.pruneEvent) {
    events.push(appendTranscriptEntry({
      sessionKey: input.sessionKey,
      agentId: input.agentId,
      role: "event",
      text: `Context window pruned from ${input.route.promptWindow.tokensBefore} to ${input.route.promptWindow.tokensAfter} estimated tokens. Transcript preserved.`,
      runId: input.runId,
      source: input.source,
      metadata: input.route.promptWindow.pruneEvent,
    }, { paths: input.paths }));
  }
  if (input.route.promptWindow.autoCompactEvent) {
    const event = input.route.promptWindow.autoCompactEvent;
    events.push(appendTranscriptEntry({
      sessionKey: input.sessionKey,
      agentId: input.agentId,
      role: "event",
      text: event.event === "auto_compact_required"
        ? `Auto-compact threshold reached at ${event.utilizationPercent.toFixed(1)}% utilization. Checkpoint/handoff/compact should run.`
        : `Auto-compact warning threshold reached at ${event.utilizationPercent.toFixed(1)}% utilization. Prepare checkpoint/handoff.`,
      runId: input.runId,
      source: input.source,
      metadata: event,
    }, { paths: input.paths }));
  }
  return events;
}

export async function runMindStoneChatTurn(input: MindStoneChatTurnInput): Promise<MindStoneChatTurnResult> {
  // The core chat turn (the terminal's, and the in-process App Engine API's) runs in the default store only (#391). A
  // User agent's id is refused before anything is read or written: this turn doesn't take an agent store yet.
  const resolved = tryPathsForAgent(input.agentId, { config: input.config });
  if (!resolved.ok) throw resolved.error;
  if (resolved.paths.store === "user") throw new AgentPathsError("not_allowed", input.agentId);
  const paths = defaultAgentPaths();
  const message = input.message.trim();
  if (!message) throw new Error("chat message is required");

  const runId = `run_${Date.now().toString(36)}_${randomUUID().slice(0, 8)}`;
  // Data classification (#324): one policy for this loaded config. Off, nothing below changes.
  const classification = classificationPolicyFor(input.config);
  // A writer outside the gateway labels at `hostLevel`, raised by detectors (§2.3).
  const userLabel = labelEntry(classification.policy, { text: message, floor: classification.policy.hostLevel });
  const userEntry = appendTranscriptEntry({
    sessionKey: input.sessionKey,
    agentId: input.agentId,
    role: "user",
    text: message,
    source: input.source,
    runId,
    metadata: {
      event: "user_message",
      source: input.source?.substrate ?? "mindstone-chat",
      ...(input.scope ? { scope: input.scope } : {}),
      ...input.metadata,
    },
    ...(userLabel ? { classification: userLabel } : {}),
  });

  const entries = readTranscriptEntries(input.sessionKey);
  const ownerContext = input.ownerContext !== false;
  // The onboarding seed carries the owner's project context and asks the
  // model to act as the owner's companion: owner sessions only (#70).
  const identityFormation = ownerContext
    ? buildIdentityFormationPrompt({
        agentId: input.agentId,
        entries,
        config: input.config,
      })
    : undefined;
  const currentHandoff = readCurrentHandoff();
  // A handoff is replayed only into the session that wrote it, as the gateway does (#38): the handoff
  // file is install-wide, and another session's verbatim tail must not reach this one (#324 §2.3).
  const handoffReplay = ownerContext && currentHandoff
    && handoffSessionKey(currentHandoff.text) === input.sessionKey
    && !hasReplayedHandoff(entries, currentHandoff.sha256)
    ? {
        path: currentHandoff.path,
        sha256: currentHandoff.sha256,
        updatedAt: currentHandoff.updatedAt,
        text: currentHandoff.text,
        tokenEstimate: currentHandoff.tokenEstimate,
      }
    : undefined;

  // Preflight (§3.2, §3.5): the same ledger and decision as the gateway's route. A refusal asks no
  // model; a route runs this turn on the cleared model and leaves the agent's setting alone.
  const historyMode = input.runner?.id === "pi-session" || input.provider.id === "pi-session" ? "session" : "transcript";
  // Decided and recorded one turn at a time per conversation (in this process), as the gateway does.
  const classified = !classification.enabled ? undefined : await withConversationClassificationLock(input.sessionKey, async () => {
    const decided = await classifyTurn({
      loaded: classification,
      sessionKey: input.sessionKey,
      history: historyMode,
      entries,
      handoffText: handoffReplay?.text,
      model: input.model.id,
      actor: { audience: ownerContext ? "owner" : "tenant", agentId: input.agentId, sessionKey: input.sessionKey, delegateChild: false },
      purpose: "chat_reply",
      // A route target must be one this provider lists (Pi answers an unknown id on its default model)
      // and its window must take the conversation (§3.2).
      fits: (candidate) => routeTargetFitsProvider(input.provider, candidate, entries, reservedPromptTokens(input.metadata)),
    });
    // The level is recorded before the model is asked: a turn that fails half-way may still be in the session.
    if (decided && decided.outcome.outcome !== "refuse") recordTurnClassification({ classified: decided, entries, sessionKey: input.sessionKey, runId, surface: input.source?.substrate ?? "mindstone-chat" });
    return decided;
  });
  const noticeSurface = noticeSurfaceOf(input.source?.substrate ?? "mindstone-chat");
  // A refused turn: no model asked; the notice is a classification_decision event, returned as the reply.
  const refusedTurn = (outcome: Extract<PreflightOutcome, { outcome: "refuse" }>): MindStoneChatTurnResult => {
    const refusal = appendTranscriptEntry({
      sessionKey: input.sessionKey,
      agentId: input.agentId,
      role: "event",
      text: classificationNoticeText(classification.policy, outcome, noticeSurface),
      source: input.source,
      runId,
      metadata: { event: "classification_decision", ...classificationResponseField(outcome), why: outcome.why, ...(input.scope ? { scope: input.scope } : {}) },
      classification: { level: outcome.level, by: "inherited", ...(outcome.reasons.length ? { reasons: [...outcome.reasons] } : {}) },
    });
    const now = new Date().toISOString();
    const window = planMindStonePromptWindow({ entries, model: input.model, config: input.config, reservedTokens: reservedPromptTokens(input.metadata) });
    return {
      ok: true,
      runId,
      sessionKey: input.sessionKey,
      agentId: input.agentId,
      provider: input.provider.id,
      model: input.model.id,
      userEntry,
      assistantEntry: refusal,
      events: [refusal],
      promptWindow: {
        mode: window.policy.mode,
        pruned: window.pruned,
        tokensBefore: window.tokensBefore,
        tokensAfter: window.tokensAfter,
        promptEntries: window.promptEntries.length,
        prunedEntries: window.prunedEntries.length,
      },
      runner: { id: "classification", mode: "refused", startedAt: now, completedAt: now, durationMs: 0, runId, surface: input.source?.substrate ?? "mindstone-chat" },
      classification: classificationResponseField(outcome),
    };
  };
  if (classified) {
    if (classified.outcome.outcome === "refuse") {
      recordTurnClassification({ classified, entries, sessionKey: input.sessionKey, runId, surface: input.source?.substrate ?? "mindstone-chat" });
      return refusedTurn(classified.outcome);
    }
  }
  const turnModel: MindStoneModelInfo = classified?.outcome.outcome === "route" ? { ...input.model, id: classified.outcome.model } : input.model;

  const workflowOutcome = runMindStoneWorkflow({
    config: input.config,
    workflowId: input.route?.workflowId,
    personaId: input.route?.personaId,
    turn: {
      agentId: input.agentId,
      sessionKey: input.sessionKey,
      sourceChannel: input.source?.channel,
      sourceSubstrate: input.source?.substrate,
      messageText: [...entries].reverse().find((entry) => entry.role === "user")?.text,
    },
  });
  // Deterministic routing authority (App Engine): request > workflow decision > the agent's own persona > config rules/active.
  const personaResolution = input.route?.personaId
    ? loadRoutePersonaContextById({
        config: input.config,
        personaId: input.route.personaId,
        reason: "forced:request",
      })
    : workflowOutcome?.decision?.personaId
    ? loadRoutePersonaContextById({
        config: input.config,
        personaId: workflowOutcome.decision.personaId,
        reason: `workflow:${workflowOutcome.workflowId}/step:${workflowOutcome.decision.stepId}`,
      })
    : resolveRoutePersonaContext({
        config: input.config,
        agentId: input.agentId,
        sessionKey: input.sessionKey,
        sourceChannel: input.source?.channel,
        sourceSubstrate: input.source?.substrate,
      });

  // The answering persona's skills and knowledge bases (#125). A run without
  // the owner's context here is an App Engine tenant run.
  const turnComponents = resolveTurnComponents({
    persona: personaResolution.persona,
    failedPersonaId: personaResolution.error ? personaResolution.resolution?.personaId : undefined,
    decision: decisionForAnsweringPersona(workflowOutcome?.decision, input.route?.personaId),
    privateAllowed: privateKnowledgebasesAllowed(ownerContext ? "owner" : "tenant"),
  });
  // The knowledge bases this turn reads (#530): decided once, for the default store this turn runs in.
  const turnKnowledgebases = knowledgebasesForTurn({ config: input.config, paths, audience: ownerContext ? "owner" : "tenant", components: turnComponents });

  // Walked once and shared: the recall provider and the invariant tier both read
  // the same files, and the tier must not depend on the vector store being up.
  const fileMemoryDocuments = discoverFileMemoryDocuments({ config: input.config });

  const runner = input.runner ?? createProviderRouteAgentRunner();
  const streamOptions = resolveRunnerStreamOptions(input);
  let ran: Awaited<ReturnType<typeof runAgentRunner>>;
  // Every model call of this turn runs in its classification scope (#324 PR 3, §3.1), closed when the turn ends.
  const callScope: ClassificationCallScope | undefined = classified
    ? {
        loaded: classification,
        ...(classified.outcome.outcome !== "refuse" ? { ticket: classified.outcome.ticket } : {}),
        level: () => {
          const now = historyMode === "session" ? sidecarLevel(classification.policy, readConversationSidecar(input.sessionKey)) : undefined;
          return maxLevel(classification.policy.order, [classified.ledger.level, ...(now ? [now.level] : [])], classification.policy.defaultLevel);
        },
        reasons: classified.ledger.reasons,
        purpose: "chat_reply",
        sessionKey: input.sessionKey,
      }
    : undefined;
  try {
    const runTurn = () => runAgentRunner({
      runner,
      streamOptions,
      onRunnerStreamEvent: input.onRunnerStreamEvent,
      runInput: {
        agentId: input.agentId,
        sessionKey: input.sessionKey,
        entries,
        model: turnModel,
        provider: input.provider,
        identityContext: ((context) => (ownerContext || !context ? context : { ...context, userMarkdown: undefined, userPath: undefined }))(
          loadRouteIdentityContext({ agentId: input.agentId, config: input.config, configPath: input.configPath }),
        ),
        personaContext: personaResolution.context,
        contextManagement: input.config?.contextManagement,
        reservedTokens: reservedPromptTokens(input.metadata),
        handoffReplay,
        identityFormation,
        // With this install's ids, so a proposal never copies the example's (#160).
        // A name change (#543) only for an agent the Agents page can rename: an owner turn of any other gets no instruction.
        ownerInstructions: ownerContext
          ? [personaProposalInstructions(personaComponentCatalogFromConfig(input.config), lastPersonaProposalFeedback(entries)), ...(!input.scope && agentRenameTarget(input.config, input.configPath, input.agentId) ? [AGENT_RENAME_PROPOSAL_INSTRUCTIONS] : [])].join("\n\n")
          : undefined,
        memoryRecall: {
          enabled: isAutoRecallEnabled(input.config),
          // One query embedding for memory and KB recall (#125 §5).
          provider: ((embedder) => selectMemoryRecallProvider({
            sqlite: input.config?.memory?.vectorStore === "sqlite-vec" ? createSqliteMemoryRecallProvider({ config: input.config, embeddingProvider: embedder }) : undefined,
            localDocuments: input.config?.memory?.localDocuments,
            fileMemory: fileMemoryDocuments,
            knowledgebases: createKnowledgebaseRecallProvider(turnKnowledgebases, { paths, embedder }),
          }))(sharedQueryEmbedder(createMemoryEmbeddingProvider(input.config))),
          config: input.config?.memory?.recall,
          scope: input.recallScope ?? input.scope,
          // An App Engine run that isn't the owner's never gets the owner's chats,
          // even when its recall scope comes out empty (#106 review).
          excludeOwnerTranscripts: !ownerContext,
          paths,
        },
        invariants: {
          enabled: input.config?.memory?.invariants?.enabled !== false,
          documents: [...(input.config?.memory?.localDocuments ?? []), ...fileMemoryDocuments].filter(
            (document) => ownerContext || document.metadata?.invariantAudience === "all",
          ),
          maxPromptTokens: input.config?.memory?.invariants?.maxPromptTokens,
        },
        memoryIndex: {
          enabled: ownerContext && input.config?.memory?.index?.enabled !== false,
          documents: fileMemoryDocuments,
          maxPromptTokens: input.config?.memory?.index?.maxPromptTokens,
        },
        // Installed skills, and how to propose one (#104): the owner's turns only. In full: a CLI chat runs no
        // gateway tools, so it has no skill_load to load a catalog's skills with (#342 item 5).
        // What happened to the skill proposal in the agent's last reply (#448), as on the gateway.
        skills: { enabled: ownerContext, skillsDir: skillsDirFromConfig(input.config), only: turnComponents.skills, loadOnDemand: false, lastProposalFeedback: ownerContext ? lastSkillProposalFeedback(entries) : undefined, listAvailable: skillsListAvailable(input.config), onFullForm: () => recordTerminalSkillsFullForm(skillsDirFromConfig(input.config)) },
        signal: input.signal,
        // With classification on, the Pi provider's last check on the model it actually resolved.
        metadata: classified ? { ...input.metadata, [CLASSIFICATION_MODEL_CHECK_METADATA_KEY]: classificationModelCheck({ classified, sessionKey: input.sessionKey }) } : input.metadata,
        runContext: {
          runId,
          surface: input.source?.substrate ?? "mindstone-chat",
          metadata: input.metadata,
        },
      },
    });
    ran = callScope ? await withClassificationScope(callScope, runTurn) : await runTurn();
  } catch (error) {
    // A model call the guarded runtime refused mid-turn (a fallback model, Pi's compaction, a payload
    // carrying data the model isn't cleared for): nothing was sent by it, and the user is told.
    if (classified && callScope?.refused && isClassificationRefusal(error) && !(error instanceof ClassificationModelCheckError)) {
      const stopped = callScope.refused;
      if (stopped.why === "payload") {
        try {
          raiseConversationLevel(classification.policy, { sessionKey: input.sessionKey, level: stopped.level, reasons: stopped.reasons });
        } catch {
          // Not raised: the next turn's own checks still apply.
        }
      }
      const refusal: Extract<PreflightOutcome, { outcome: "refuse" }> = { outcome: "refuse", requestedModel: stopped.model, why: "uncleared", level: stopped.level, reasons: stopped.reasons.length ? stopped.reasons : [...classified.ledger.reasons], ruleId: stopped.why === "payload" ? "backstop.payload" : `runtime.${stopped.why}` };
      recordTurnClassification({ classified: { ...classified, outcome: refusal }, entries, sessionKey: input.sessionKey, runId, surface: input.source?.substrate ?? "mindstone-chat" });
      return refusedTurn(refusal);
    }
    // The model the turn would really reach isn't cleared: nothing was sent, and the user is told.
    if (classified && error instanceof ClassificationModelCheckError) {
      const refusal: Extract<PreflightOutcome, { outcome: "refuse" }> = { outcome: "refuse", requestedModel: error.model, why: "uncleared", level: error.level, reasons: classified.ledger.reasons, ruleId: "model_check" };
      // Nothing was sent: this turn's raise goes, and the refusal is recorded like any other.
      try {
        dropConversationRaise({ sessionKey: input.sessionKey, runId });
      } catch {
        // The raise stays: the conversation is held at the higher level, which is safe.
      }
      recordTurnClassification({ classified: { ...classified, outcome: refusal }, entries, sessionKey: input.sessionKey, runId, surface: input.source?.substrate ?? "mindstone-chat" });
      return refusedTurn(refusal);
    }
    throw error;
  } finally {
    if (callScope) callScope.closed = true;
  }
  const { route, streamEvents } = ran;

  const events: TranscriptEntry[] = [];
  for (const workflowEvent of workflowOutcome?.events ?? []) {
    events.push(appendTranscriptEntry({
      sessionKey: input.sessionKey,
      agentId: input.agentId,
      role: "event",
      text: workflowEvent.text,
      source: input.source,
      metadata: workflowEvent.metadata,
      runId,
    }));
  }
  if (personaResolution.error) {
    events.push(appendTranscriptEntry({
      sessionKey: input.sessionKey,
      agentId: input.agentId,
      role: "event",
      text: `Persona overlay failed to load (${personaResolution.resolution?.personaId ?? "unknown"}): ${personaResolution.error}`,
      source: input.source,
      metadata: { event: "persona_load_failed", personaId: personaResolution.resolution?.personaId, reason: personaResolution.resolution?.reason },
      runId,
    }));
  }
  if (route.identityFormation?.enabled) {
    events.push(appendTranscriptEntry({
      sessionKey: input.sessionKey,
      agentId: input.agentId,
      role: "event",
      text: "Injected first-activation identity formation prompt into context.",
      runId,
      source: input.source,
      metadata: {
        event: "identity_formation_prompted",
        mode: route.identityFormation.mode,
        durable: false,
      },
    }));
  }
  if (route.handoffReplay) {
    events.push(appendTranscriptEntry({
      sessionKey: input.sessionKey,
      agentId: input.agentId,
      role: "event",
      text: `Replayed current handoff into prompt context from ${route.handoffReplay.path}.`,
      runId,
      source: input.source,
      metadata: {
        event: "handoff_replayed",
        handoff: {
          path: route.handoffReplay.path,
          sha256: route.handoffReplay.sha256,
          updatedAt: route.handoffReplay.updatedAt,
          tokenEstimate: route.handoffReplay.tokenEstimate,
        },
        durable: false,
      },
    }));
  }

  events.push(...appendPromptWindowEvents({
    paths,
    sessionKey: input.sessionKey,
    agentId: input.agentId,
    runId,
    source: input.source,
    route,
  }));

  if (route.invariants && route.invariants.total > 0) {
    const { full, degraded, omitted, total } = route.invariants;
    events.push(appendTranscriptEntry({
      sessionKey: input.sessionKey,
      agentId: input.agentId,
      role: "event",
      text: `Injected ${full} of ${total} always-in-force rule(s) in full${degraded ? `, ${degraded} shortened` : ""}${omitted ? `, ${omitted} omitted` : ""}.`,
      runId,
      source: input.source,
      metadata: {
        event: "memory_invariants_injected",
        full,
        degraded,
        omitted,
        total,
        promptTokens: route.invariants.tokens,
        admissions: route.invariants.admissions,
      },
    }));
  }

  if (route.memoryIndex && route.memoryIndex.total > 0) {
    const { full, degraded, omitted, total } = route.memoryIndex;
    events.push(appendTranscriptEntry({
      sessionKey: input.sessionKey,
      agentId: input.agentId,
      role: "event",
      text: `Injected the memory index: ${full} of ${total} entries in full${degraded ? `, ${degraded} shortened` : ""}${omitted ? `, ${omitted} omitted` : ""}.`,
      runId,
      source: input.source,
      metadata: {
        event: "memory_index_injected",
        full,
        degraded,
        omitted,
        total,
        promptTokens: route.memoryIndex.tokens,
      },
    }));
  }

  if (route.memoryRecall?.hits.length) {
    events.push(appendTranscriptEntry({
      sessionKey: input.sessionKey,
      agentId: input.agentId,
      role: "event",
      text: `Injected ${route.memoryRecall.hits.length} recalled memory chunk(s) into prompt context.`,
      runId,
      source: input.source,
      metadata: {
        event: "memory_recall_injected",
        query: route.memoryRecall.query,
        hitCount: route.memoryRecall.hits.length,
        promptTokens: route.memoryRecall.promptTokens,
        diagnostics: route.memoryRecall.diagnostics,
        hits: route.memoryRecall.hits.map((hit) => ({
          id: hit.id,
          chunkId: hit.chunkId,
          title: hit.title,
          score: hit.score,
          providerScore: typeof hit.metadata?.providerScore === "number" ? hit.metadata.providerScore : undefined,
          recallMode: typeof hit.metadata?.recallMode === "string" ? hit.metadata.recallMode : undefined,
          scri: hit.metadata?.scri,
        })),
      },
    }));
  }

  const runnerStreamTranscriptEvents = appendRunnerStreamTranscriptEvents({
    paths,
    sessionKey: input.sessionKey,
    agentId: input.agentId,
    runId,
    source: input.source,
    streamEvents,
    streamOptions,
  });
  events.push(...runnerStreamTranscriptEvents);

  // Action-proposal discipline (issues #21/#22): the reply is scanned for
  // fenced proposal blocks (memory writes, calendar mutations), which become
  // PENDING ProposedActions + audit events and are stripped from the visible
  // reply — nothing consequential executes without an explicit approval.
  const extracted = applyActionProposalDiscipline({
    replyText: route.result.text,
    content: route.result.content,
    sessionKey: input.sessionKey,
    agentId: input.agentId,
    origin: input.source?.substrate ?? "chat",
    source: input.source,
    runId,
    // Only the owner's turns may propose a persona (#105).
    allowPersona: ownerContext,
    allowSkill: ownerContext,
    // The agent's own name change (#543): the owner's unscoped turns (never an App Engine run), for an agent the Agents
    // page lists.
    allowRename: ownerContext && !input.scope,
    currentName: () => agentRenameTarget(input.config, input.configPath, input.agentId),
    componentCatalog: () => personaComponentCatalogFromConfig(input.config),
    approvalsNote: ownerContext ? input.approvalsNote : undefined,
  });
  events.push(...extracted.events);

  const routeNotice = classified ? classificationNoticeText(classification.policy, classified.outcome, noticeSurface) : undefined;
  const assistantEntry = appendTranscriptEntry({
    sessionKey: input.sessionKey,
    agentId: input.agentId,
    role: "assistant",
    // The route note is the runtime's, after the reply, like the approvals note (§4.3).
    text: routeNotice ? (extracted.text ? `${extracted.text}\n\n${routeNotice}` : routeNotice) : extracted.text,
    content: extracted.content,
    source: input.source,
    runId,
    metadata: {
      event: "assistant_response",
      provider: input.provider.id,
      model: turnModel.id,
      usage: route.result.usage,
      runner: route.runner,
      providerDiagnostics: providerDiagnosticsFromChatResult(route.result),
      // Which of the answering persona's components were in play (#125).
      ...(turnComponents.personaId
        ? {
            personaComponents: personaComponentsSummary(
              turnComponents,
              route.skills,
              unknownKnowledgebaseIds(turnComponents.stepKnowledgebases, [
                turnKnowledgebases.installDir,
                personaResolution.persona ? personaKnowledgebasesDir(personaResolution.persona.dir) : undefined,
              ]),
            ),
          }
        : {}),
      ...(input.scope ? { scope: input.scope } : {}),
    },
    // A reply written from the turn's context is at the turn's level (§2.3), with the model it ran on.
    ...(classified
      ? { classification: { level: classified.ledger.level, by: "inherited" as const, ...(classified.ledger.reasons.length ? { reasons: [...classified.ledger.reasons] } : {}), model: turnModel.id, ...(classified.outcome.outcome === "route" ? { requestedModel: classified.outcome.requestedModel } : {}) } }
      : {}),
  });

  return {
    ok: true,
    runId,
    sessionKey: input.sessionKey,
    agentId: input.agentId,
    provider: input.provider.id,
    model: turnModel.id,
    userEntry,
    assistantEntry,
    events,
    identityContext: route.identityContext,
    personaContext: route.personaContext,
    workflow: workflowOutcome
      ? { workflowId: workflowOutcome.workflowId, reason: workflowOutcome.reason, failed: workflowOutcome.failed, decision: workflowOutcome.decision, ...(workflowOutcome.tried ? { tried: workflowOutcome.tried } : {}) }
      : undefined,
    promptWindow: {
      mode: route.promptWindow.policy.mode,
      pruned: route.promptWindow.pruned,
      tokensBefore: route.promptWindow.tokensBefore,
      tokensAfter: route.promptWindow.tokensAfter,
      promptEntries: route.promptWindow.promptEntries.length,
      prunedEntries: route.promptWindow.prunedEntries.length,
      autoCompact: route.promptWindow.autoCompactEvent,
    },
    handoffReplay: route.handoffReplay
      ? {
          path: route.handoffReplay.path,
          sha256: route.handoffReplay.sha256,
          updatedAt: route.handoffReplay.updatedAt,
          tokenEstimate: route.handoffReplay.tokenEstimate,
        }
      : undefined,
    memoryRecall: route.memoryRecall
      ? {
          query: route.memoryRecall.query,
          hitCount: route.memoryRecall.hits.length,
          promptTokens: route.memoryRecall.promptTokens,
          hits: route.memoryRecall.hits.map((hit) => ({ id: hit.id, title: hit.title, score: hit.score })),
          rejectedCount: route.memoryRecall.diagnostics?.rejected.length,
        }
      : undefined,
    runner: route.runner,
    ...(classified ? { classification: classificationResponseField(classified.outcome) } : {}),
    runnerStream: streamOptions.persistTranscriptEvents
      ? {
          eventCount: streamEvents.length,
          persistedEventCount: runnerStreamTranscriptEvents.length,
        }
      : undefined,
  };
}

export function planMindStonePromptWindow(input: {
  entries: TranscriptEntry[];
  model: MindStoneModelInfo;
  config?: MindStoneConfig;
  reservedTokens?: number;
}) {
  return buildPromptWindow({
    entries: input.entries,
    contextWindowTokens: input.model.contextWindowTokens ?? 128_000,
    policy: input.config?.contextManagement,
    reservedTokens: input.reservedTokens,
  });
}

/**
 * Whether a classification route target can take a CLI chat turn (#324 PR 3, §3.2): on Pi providers
 * it must be a model the provider lists (Pi answers an unknown id on its default model) and its context
 * window must take the conversation; a provider that lists no windows (the mock) takes any.
 */
async function routeTargetFitsProvider(provider: MindStoneModelProvider, model: string, entries: readonly TranscriptEntry[], reservedTokens: number): Promise<boolean> {
  if (provider.id !== "pi" && provider.id !== "pi-session") return true;
  let listed: MindStoneModelInfo | undefined;
  try {
    listed = (await provider.listModels()).find((info) => info.id === model);
  } catch {
    return false;
  }
  if (!listed) return false;
  const window = listed.contextWindowTokens;
  if (!window || !Number.isFinite(window) || window <= 0) return true;
  return entries.reduce((sum, entry) => sum + estimatePromptTokens(entry.text ?? ""), 0) + Math.max(0, reservedTokens) <= window;
}

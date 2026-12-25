import { buildPromptWindow, estimatePromptTokens, type PromptWindowBuildResult } from "../context/index.js";
import { buildMindStoneSkillsPrompt, type MindStoneSkillsPromptResult } from "../skills/prompt.js";
import type { ContextManagementPolicy } from "../context/index.js";
import {
  buildInvariantPromptFromDocuments,
  buildMemoryIndexPromptFromDocuments,
  defaultInvariantBudgetTokens,
  defaultMemoryIndexBudgetTokens,
  recallMindStoneMemory,
  type InvariantPromptResult,
  type MemoryIndexPromptResult,
  type MemoryDocument,
  type MemoryRecallConfig,
  type MemoryRecallProvider,
  type MemoryRecallResult,
} from "../memory/index.js";
import type { MindStoneIdentity } from "../identity/index.js";
import type { MindStoneChatMessage, MindStoneChatResult, MindStoneModelInfo, MindStoneModelProvider } from "../provider/index.js";
import type { MindStoneRoutePersonaContext, MindStoneRoutePersonaContextSummary } from "../persona/types.js";
import type { TranscriptEntry } from "../transcript/index.js";
import type { MemoryRecallCheck } from "../memory/recall-check.js";
import type { MindStoneRuntimePaths } from "../paths/runtime.js";
import { stripGatewayNotes } from "../channels/gateway-notes.js";

export type MindStoneHandoffReplay = {
  path: string;
  sha256: string;
  updatedAt?: string;
  text: string;
  tokenEstimate: number;
};

export type MindStoneIdentityFormationPrompt = {
  enabled: boolean;
  promptText: string;
  mode?: string;
};

export type MindStoneRouteIdentityContext = Pick<MindStoneIdentity, "name" | "identityMarkdown" | "userMarkdown"> & {
  identityPath?: string;
  userPath?: string;
};

export type MindStoneRouteIdentityContextSummary = {
  injected: boolean;
  name?: string;
  identityPath?: string;
  userPath?: string;
  tokenEstimate: number;
};

export type MindStoneRouteInput = {
  agentId: string;
  sessionKey: string;
  entries: TranscriptEntry[];
  model: MindStoneModelInfo;
  provider: MindStoneModelProvider;
  identityContext?: MindStoneRouteIdentityContext;
  personaContext?: MindStoneRoutePersonaContext;
  contextManagement?: ContextManagementPolicy;
  reservedTokens?: number;
  protectedEntryIds?: string[];
  handoffReplay?: MindStoneHandoffReplay;
  /**
   * A connector's framed history block for this turn (Synapse
   * contextMessages): put in front of the latest user message in this prompt
   * only, never stored as the user's words. It travels in the user message,
   * not a system message, so quoted history never gains a system prompt's
   * authority, and the pi-session runner (which sends only the latest user
   * message) still carries it.
   */
  connectorContext?: { promptText: string };
  identityFormation?: MindStoneIdentityFormationPrompt;
  /** Standing instructions for the owner's turns only, e.g. how to propose a persona (#105). */
  ownerInstructions?: string;
  memoryRecall?: {
    enabled?: boolean;
    provider?: MemoryRecallProvider;
    config?: MemoryRecallConfig;
    /** App Engine / Agent Mesh scope filter — scoped documents recall only at their exact scope. */
    scope?: Record<string, string>;
    /** Not the owner's turn: the owner's chat transcripts are left out (#106 review). */
    excludeOwnerTranscripts?: boolean;
    /** The recall check (#317 PR C), when on for this turn: drops the memories the decision model is sure are not relevant. */
    check?: MemoryRecallCheck;
    /** The turn's agent store (#391): the weights read live and the recall-usage log. Absent: the default store. */
    paths?: MindStoneRuntimePaths;
  };
  /**
   * Always-in-force rules. Sourced from memory FILES rather than the vector
   * store on purpose: an invariant is a frontmatter fact, so the constitution
   * still loads when the embedder is down.
   */
  invariants?: {
    /** Defaults to enabled when documents are supplied. */
    enabled?: boolean;
    documents?: MemoryDocument[];
    maxPromptTokens?: number;
  };
  /**
   * The memory index. Same reasoning as invariants: it is the map of what the
   * agent knows, so gating it on similarity to the current turn is what makes
   * an agent confidently report absence.
   */
  memoryIndex?: {
    enabled?: boolean;
    documents?: MemoryDocument[];
    maxPromptTokens?: number;
  };
  /**
   * The conversation's working note (#201), rendered: placed after the stable prefix (identity, rules,
   * persona, skills, handoff) and just before recall, so a note that hasn't changed keeps the prefix
   * the same for the prompt cache.
   */
  workingNote?: { promptText: string };
  /** The conversation's plan (#342 item 3), the agent's own todo list: placed beside the working note. */
  todoPlan?: { promptText: string };
  /** Installed skills (#104): the owner's turns only. */
  skills?: {
    enabled?: boolean;
    skillsDir?: string;
    /** The active persona's skills (#125); absent: every installed skill. */
    only?: string[];
    /**
     * The catalog form (#342 item 5): one line per skill, loaded with skill_load. Only for a turn that is
     * offered skill_load (the gateway's pi-session turns); absent or false: every skill's full text.
     */
    loadOnDemand?: boolean;
    /** What happened to the skill proposal in the agent's last reply (#448): `lastSkillProposalFeedback`'s line. */
    lastProposalFeedback?: string;
    /** The "Available to turn on" block (#462); absent: on. */
    listAvailable?: boolean;
    /** The turn is offered skill_describe (#462). */
    describeTool?: boolean;
    /** The personas and workflows whose lists bring each off-by-default skill on (#462). */
    comesWith?: Readonly<Record<string, readonly string[]>>;
    /** Called when the turn carries skills in full (not the catalog), so none can be loaded and counted (#462). */
    onFullForm?: () => void;
  };
  signal?: AbortSignal;
  metadata?: Record<string, unknown>;
};

export type MindStoneRoutePlan = {
  agentId: string;
  sessionKey: string;
  model: MindStoneModelInfo;
  promptWindow: PromptWindowBuildResult;
  messages: MindStoneChatMessage[];
  identityContext?: MindStoneRouteIdentityContextSummary;
  personaContext?: MindStoneRoutePersonaContextSummary;
  identityFormation?: MindStoneIdentityFormationPrompt;
  memoryRecall?: MemoryRecallResult;
  invariants?: InvariantPromptResult;
  memoryIndex?: MemoryIndexPromptResult;
  skills?: Omit<MindStoneSkillsPromptResult, "promptText">;
  handoffReplay?: MindStoneHandoffReplay;
  /** The working note's size in this prompt (#201), when one was placed. */
  workingNote?: { chars: number; tokens: number };
};

export type MindStoneRouteResult = MindStoneRoutePlan & {
  result: MindStoneChatResult;
};

function transcriptEntryToChatMessage(entry: TranscriptEntry): MindStoneChatMessage | undefined {
  if (entry.role !== "system" && entry.role !== "user" && entry.role !== "assistant" && entry.role !== "tool") return undefined;
  // A stored reply ends with the runtime's notes (where to approve, why a proposal wasn't saved).
  // They were said to the owner about that turn, not by the model: left in, the model reads them
  // as its own words and writes them again (#307).
  if (entry.role === "assistant") {
    return {
      role: entry.role,
      text: entry.text === undefined ? entry.text : stripGatewayNotes(entry.text).trim(),
      content: typeof entry.content === "string" ? stripGatewayNotes(entry.content).trim() : entry.content,
      sourceEntryId: entry.id,
    };
  }
  return {
    role: entry.role,
    text: entry.text,
    content: entry.content,
    sourceEntryId: entry.id,
  };
}

function identityContextPrompt(identityContext: MindStoneRouteIdentityContext | undefined): string | undefined {
  if (!identityContext?.identityMarkdown?.trim() && !identityContext?.userMarkdown?.trim()) return undefined;
  const sections = [
    [
      "MindStone standing identity context. Treat this as durable orientation for the agent and user, not as a conversation transcript.",
      "You are operating as the configured MindStone agent for this runtime. Do not identify as the underlying model/provider (for example ChatGPT, Claude, or Gemini) unless the user specifically asks about the substrate/model.",
      "If the identity file gives you no name of your own, present yourself simply as the user's MindStone assistant: do not invent a name, do not fall back to provider identity, and do not comment on your own setup.",
    ].join("\n"),
  ];
  if (identityContext.identityMarkdown?.trim()) {
    sections.push(["## IDENTITY.md", identityContext.identityMarkdown.trim()].join("\n\n"));
  }
  if (identityContext.userMarkdown?.trim()) {
    sections.push(["## USER.md", identityContext.userMarkdown.trim()].join("\n\n"));
  }
  return sections.join("\n\n");
}

function summarizeIdentityContext(
  identityContext: MindStoneRouteIdentityContext | undefined,
  promptText: string | undefined,
): MindStoneRouteIdentityContextSummary | undefined {
  if (!promptText) return undefined;
  return {
    injected: true,
    name: identityContext?.name,
    identityPath: identityContext?.identityPath,
    userPath: identityContext?.userPath,
    tokenEstimate: estimatePromptTokens(promptText),
  };
}

export function buildMindStoneRoutePlan(input: Omit<MindStoneRouteInput, "provider" | "signal" | "memoryRecall"> & { memoryRecall?: MemoryRecallResult }): MindStoneRoutePlan {
  const identityPromptText = identityContextPrompt(input.identityContext);
  const identityContext = summarizeIdentityContext(input.identityContext, identityPromptText);
  const personaPromptText = input.personaContext?.promptText?.trim() ? input.personaContext.promptText.trim() : undefined;
  const personaContext: MindStoneRoutePersonaContextSummary | undefined = personaPromptText && input.personaContext
    ? {
        injected: true,
        personaId: input.personaContext.personaId,
        reason: input.personaContext.reason,
        tokenEstimate: estimatePromptTokens(personaPromptText),
      }
    : undefined;
  const contextWindowTokens = input.model.contextWindowTokens ?? 128_000;
  const invariants = input.invariants?.enabled === false || !input.invariants?.documents?.length
    ? undefined
    : buildInvariantPromptFromDocuments(input.invariants.documents, {
        maxPromptTokens: input.invariants.maxPromptTokens ?? defaultInvariantBudgetTokens(contextWindowTokens),
      });
  const memoryIndex = input.memoryIndex?.enabled === false || !input.memoryIndex?.documents?.length
    ? undefined
    : buildMemoryIndexPromptFromDocuments(input.memoryIndex.documents, {
        maxPromptTokens: input.memoryIndex.maxPromptTokens ?? defaultMemoryIndexBudgetTokens(contextWindowTokens),
      });
  const skills = input.skills?.enabled && input.skills.skillsDir
    ? buildMindStoneSkillsPrompt(input.skills.skillsDir, {
        only: input.skills.only,
        loadOnDemand: input.skills.loadOnDemand === true,
        lastProposalFeedback: input.skills.lastProposalFeedback,
        listAvailable: input.skills.listAvailable,
        describeTool: input.skills.describeTool,
        comesWith: input.skills.comesWith,
      })
    : undefined;
  // Skills in full on this turn (#462): a skill used here leaves no skill_load to count.
  if (skills && skills.mode === "full" && skills.inPrompt.length + skills.listedOnly.length > 0) {
    try {
      input.skills?.onFullForm?.();
    } catch {
      // Recording never fails a turn.
    }
  }
  const workingNoteText = input.workingNote?.promptText?.trim() ? input.workingNote.promptText.trim() : undefined;
  const todoPlanText = input.todoPlan?.promptText?.trim() ? input.todoPlan.promptText.trim() : undefined;
  const promptWindow = buildPromptWindow({
    entries: input.entries,
    contextWindowTokens,
    policy: input.contextManagement,
    reservedTokens: (input.reservedTokens ?? 0) + (identityContext?.tokenEstimate ?? 0) + (personaContext?.tokenEstimate ?? 0) + (input.memoryRecall?.promptTokens ?? 0) + (invariants?.tokens ?? 0) + (memoryIndex?.tokens ?? 0) + (skills?.tokens ?? 0) + (input.handoffReplay?.tokenEstimate ?? 0) + (input.connectorContext?.promptText ? estimatePromptTokens(input.connectorContext.promptText) : 0) + (input.identityFormation?.enabled ? estimatePromptTokens(input.identityFormation.promptText) : 0) + (input.ownerInstructions ? estimatePromptTokens(input.ownerInstructions) : 0) + (workingNoteText ? estimatePromptTokens(workingNoteText) : 0) + (todoPlanText ? estimatePromptTokens(todoPlanText) : 0),
    protectedEntryIds: input.protectedEntryIds,
  });
  const messages = promptWindow.promptEntries.map(transcriptEntryToChatMessage).filter((message): message is MindStoneChatMessage => Boolean(message));
  if (input.connectorContext?.promptText?.trim()) {
    const block = input.connectorContext.promptText.trim();
    let latestUser = -1;
    for (let index = messages.length - 1; index >= 0; index -= 1) {
      if (messages[index]!.role === "user") {
        latestUser = index;
        break;
      }
    }
    if (latestUser >= 0) {
      const message = messages[latestUser]!;
      messages[latestUser] = { ...message, text: `${block}\n\n${message.text ?? ""}` };
    } else {
      messages.push({ role: "user", text: block });
    }
  }
  if (input.memoryRecall?.promptText) {
    messages.unshift({ role: "system", text: input.memoryRecall.promptText });
  }
  // The working note sits after everything stable and before recall (#201).
  if (workingNoteText) {
    messages.unshift({ role: "system", text: workingNoteText });
  }
  // The plan sits just before the working note: both are the conversation's live state, after the stable prefix.
  if (todoPlanText) {
    messages.unshift({ role: "system", text: todoPlanText });
  }
  if (input.handoffReplay?.text) {
    messages.unshift({
      role: "system",
      text: [
        "Current MindStone handoff replay (ephemeral; do not promote to durable memory unless explicitly checkpointed):",
        input.handoffReplay.text,
      ].join("\n\n"),
    });
  }
  if (input.identityFormation?.enabled && input.identityFormation.promptText.trim()) {
    messages.unshift({ role: "system", text: input.identityFormation.promptText.trim() });
  }
  if (skills?.promptText) {
    messages.unshift({ role: "system", text: skills.promptText });
  }
  if (input.ownerInstructions?.trim()) {
    messages.unshift({ role: "system", text: input.ownerInstructions.trim() });
  }
  if (personaPromptText) {
    messages.unshift({ role: "system", text: personaPromptText });
  }
  // Identity, then the rules that bind, then the map of what is knowable, then
  // everything query-dependent. A rule that sits under recall is a rule the
  // model reads as one more retrieved snippet.
  if (memoryIndex?.promptText) {
    messages.unshift({ role: "system", text: memoryIndex.promptText });
  }
  if (invariants?.promptText) {
    messages.unshift({ role: "system", text: invariants.promptText });
  }
  if (identityPromptText) {
    messages.unshift({ role: "system", text: identityPromptText });
  }
  return {
    agentId: input.agentId,
    sessionKey: input.sessionKey,
    model: input.model,
    promptWindow,
    messages,
    identityContext,
    personaContext,
    identityFormation: input.identityFormation?.enabled ? input.identityFormation : undefined,
    memoryRecall: input.memoryRecall,
    invariants,
    memoryIndex,
    skills: skills
      ? {
          tokens: skills.tokens,
          used: skills.used,
          budget: skills.budget,
          installed: skills.installed,
          mode: skills.mode,
          inPrompt: skills.inPrompt,
          listedOnly: skills.listedOnly,
          ...(skills.only ? { only: skills.only } : {}),
          ...(skills.missing ? { missing: skills.missing } : {}),
          ...(skills.disabled ? { disabled: skills.disabled } : {}),
          ...(skills.disabledUnreadable ? { disabledUnreadable: true } : {}),
        }
      : undefined,
    handoffReplay: input.handoffReplay,
    ...(workingNoteText ? { workingNote: { chars: workingNoteText.length, tokens: estimatePromptTokens(workingNoteText) } } : {}),
  };
}

export async function planMindStoneRoute(input: MindStoneRouteInput): Promise<MindStoneRoutePlan> {
  const memoryRecall = input.memoryRecall?.enabled
    ? await recallMindStoneMemory({
        agentId: input.agentId,
        entries: input.entries,
        provider: input.memoryRecall.provider,
        config: input.memoryRecall.config,
        scope: input.memoryRecall.scope,
        excludeOwnerTranscripts: input.memoryRecall.excludeOwnerTranscripts,
        ...(input.memoryRecall.check ? { check: input.memoryRecall.check } : {}),
        ...(input.memoryRecall.paths ? { paths: input.memoryRecall.paths } : {}),
      })
    : undefined;
  return buildMindStoneRoutePlan({ ...input, memoryRecall });
}

export async function completeMindStoneRoutePlan(input: MindStoneRouteInput, plan: MindStoneRoutePlan): Promise<MindStoneRouteResult> {
  const result = await input.provider.completeChat({
    agentId: input.agentId,
    sessionKey: input.sessionKey,
    model: input.model,
    messages: plan.messages,
    transcriptEntries: input.entries,
    signal: input.signal,
    metadata: input.metadata,
  });
  return { ...plan, result };
}

export async function runMindStoneRoute(input: MindStoneRouteInput): Promise<MindStoneRouteResult> {
  const plan = await planMindStoneRoute(input);
  return completeMindStoneRoutePlan(input, plan);
}

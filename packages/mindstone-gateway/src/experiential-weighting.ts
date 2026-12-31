/**
 * Experiential weighting on the gateway (#188, #199 part 1): what writes the fields SCRI ranking reads (core's
 * experiential-weights.ts holds the stores, the cap and the log).
 *
 * Three sources, all deterministic code paths (never text a model wrote into a reply):
 * - A memory read: `mindstone_memory_read` opening a memory is a use (hits +1, last_applied now). On by default
 *   (`memory.experientialWeighting.readCounts` false turns it off). The memory tools are offered on the owner's own
 *   unscoped turns only (memory-tools.ts).
 * - The agent's `memory_feedback` tool: helped (a use) or prevented (prevented +1, last_applied now). On by default
 *   (`memory.experientialWeighting.agentFeedback` false turns it off), offered only on the turns that get the agent's
 *   save tools (agentSaveTurnTrusted: the owner's own Console turn, not a connector's, a non-owner's, a tenant's, a
 *   scoped run's, a delegated child's, an edit or a regenerate).
 * - The automatic use check (opt-in, `memory.experientialWeighting.enabled` and a decision model): after the reply,
 *   off the reply path, one decision per memory auto-recall injected; a certain yes to `used` and `depended` is a use.
 *
 * A person's own "This helped" or "This prevented a mistake" is not here and is no tool: it is one of the routes over
 * an agent's own data (#531), with the same owner rule and its own caps.
 *
 * Every source applies the owner rule: a memory is changed only when it is shared (a memory file or local document)
 * or comes from the turn's own person's conversations (core's mayWeighMemory). A use, from any source, is capped at
 * one bump per memory per conversation per UTC day.
 */
import {
  DECISION_NOT_CALIBRATED,
  EXPERIENTIAL_WEIGHTING_DEFINITION,
  WEIGHTING_DECISION_TIMEOUT_MS,
  currentClassificationScope,
  experientialWeightingSettings,
  isClassificationRefusal,
  mayWeighMemory,
  WEIGHTING_MAX_MEMORIES,
  weightingConversationKey,
  quotableOwnerText,
  recallCandidateLabel,
  recordAgentFeedback,
  recordAutomaticUse,
  redactSecrets,
  resolveWeightableMemories,
  useCapReached,
  weighInjectedMemories,
  withClassificationScope,
  withUsagePurpose,
  type ClassificationCallScope,
  type MemoryHit,
  type MemoryToolDefinition,
  type MemoryToolResult,
  type MindStoneConfig,
  type MindStoneRuntimePaths,
  type TranscriptEntry,
  type WeightingOutcome,
} from "@mindstone-agent/core";
import { AGENT_SAVE_STAND_INS, agentSaveTurnTrusted, type AgentSaveAppendEvent, type AgentSaveTurn } from "./agent-saves.js";
import type { DecisionCall } from "./decision-model.js";
import { DecisionModelRefusedError } from "./decision-model.js";

export const MEMORY_FEEDBACK_TOOL_NAME = "memory_feedback";
/** At most this many memory_feedback calls a turn, whatever their outcome. */
export const MEMORY_FEEDBACK_MAX_PER_TURN = 4;
export const WEIGHTING_QUEUE_MAX = 16;

export function memoryReadCountsOn(config: MindStoneConfig | undefined): boolean {
  return config?.memory?.experientialWeighting?.readCounts !== false;
}

export function memoryFeedbackToolOn(config: MindStoneConfig | undefined): boolean {
  return config?.memory?.experientialWeighting?.agentFeedback !== false;
}

/**
 * A memory read counts as a use: the memory resolved, the turn's person may weight it, and its one bump of the day in
 * this conversation not yet taken. Returns what happened (for tests); never throws.
 */
export function countMemoryRead(input: {
  config: MindStoneConfig | undefined;
  sessionKey: string;
  /** Who the turn is for, from what the gateway trusts (weightingCallerKey), never from the session key. */
  callerKey: string;
  turnId?: string;
  documentId: string;
  paths?: MindStoneRuntimePaths;
  now?: Date;
}): "counted" | "capped" | "not_weightable" | "off" | "failed" {
  if (!memoryReadCountsOn(input.config)) return "off";
  try {
    const memory = resolveWeightableMemories([input.documentId], { config: input.config, ...(input.paths ? { paths: input.paths } : {}) }).get(input.documentId);
    if (!memory || !mayWeighMemory(memory, input.callerKey)) return "not_weightable";
    const result = recordAutomaticUse({ memory, reason: "memory_read", conversationKey: weightingConversationKey(input.sessionKey), ...(input.turnId ? { turnId: input.turnId } : {}), ...(input.paths ? { paths: input.paths } : {}), ...(input.now ? { now: input.now } : {}) });
    return result.applied ? "counted" : "capped";
  } catch (error) {
    console.warn(`[mindstone] a memory read was not counted as a use: ${error instanceof Error ? error.message : String(error)}`);
    return "failed";
  }
}

const FEEDBACK_PARAMETERS = {
  type: "object",
  properties: {
    memoryId: { type: "string", description: "The id of a memory in front of you this turn (shown as `id:` under each recalled memory, or by mindstone_memory_search or mindstone_memory_read)." },
    // No enum: the outcome is checked in code, so a wrong one is refused with an audit event like any other refusal.
    outcome: { type: "string", description: "helped: the memory changed your answer or action. prevented: it stopped you doing a specific wrong thing you can name." },
  },
  required: ["memoryId", "outcome"],
};

type FeedbackReason = "bad_outcome" | "bad_id" | "unknown_memory" | "over_cap" | "write_failed";
const FEEDBACK_REFUSAL: Record<FeedbackReason, string> = {
  bad_outcome: "outcome must be helped or prevented",
  bad_id: "memoryId must be a memory's id",
  unknown_memory: "no memory you can give feedback on has that id in this conversation (it may not exist, it may be a document or a knowledge-base source, or it may come from someone else's conversations)",
  over_cap: `this turn already made ${MEMORY_FEEDBACK_MAX_PER_TURN} calls of this tool, the most one turn may make`,
  write_failed: "it could not be recorded (an error on the gateway)",
};

function textResult(text: string, details: Record<string, unknown>): MemoryToolResult {
  return { content: [{ type: "text", text }], details };
}

/**
 * This turn's `memory_feedback` tool, or none: on the turns that get the agent's save tools, unless turned off. Each
 * call: the memory must resolve and be one the turn's person may weight, or it is refused (one wording for "no such
 * memory" and "not yours", so nothing says another person's memory exists). One transcript event per call
 * (`agent_memory_feedback`): outcome, reason, the memory id when it was applied or capped, the tool call id. No text.
 */
export function memoryFeedbackToolForTurn(turn: AgentSaveTurn, deps: {
  appendEvent: AgentSaveAppendEvent;
  /** Who the turn is for, from what the gateway trusts (the Console admin's forwarded user id), never the session key. */
  callerKey: string;
  paths?: MindStoneRuntimePaths;
  now?: () => Date;
}): MemoryToolDefinition[] {
  const { config } = turn;
  if (config?.routing?.pi?.noExtensions) return [];
  if (!memoryFeedbackToolOn(config)) return [];
  // The same turns as memory_save: memory.agentSaves.enabled false turns this tool off too.
  if (config?.memory?.agentSaves?.enabled === false) return [];
  if (!agentSaveTurnTrusted(turn)) return [];
  const ownerKey = deps.callerKey;
  const conversationKey = weightingConversationKey(turn.sessionKey);
  const turnId = [...turn.entries].reverse().find((entry) => entry.role === "user")?.id;
  let calls = 0;
  const record = (outcome: "applied" | "capped" | "refused", detail: Record<string, unknown>) => {
    const text = outcome === "applied"
      ? `Agent memory feedback: recorded ${String(detail.feedback)} for a memory.`
      : outcome === "capped"
        ? "Agent memory feedback: already counted for that memory in this conversation today; nothing changed."
        : `Agent memory feedback: refused (${String(detail.reason)}); nothing changed.`;
    try {
      deps.appendEvent({ sessionKey: turn.sessionKey, agentId: turn.agentId, runId: turn.runId, source: turn.source, text, metadata: { event: "agent_memory_feedback", outcome, ...(turnId ? { turnId } : {}), ...detail } });
    } catch (error) {
      console.warn(`[mindstone] the agent_memory_feedback event could not be recorded: ${error instanceof Error ? error.message : String(error)}`);
    }
  };
  return [{
    name: MEMORY_FEEDBACK_TOOL_NAME,
    label: "Memory feedback",
    description: "Record that a memory in front of you this turn changed your answer or action (helped), or stopped you doing a specific wrong thing (prevented). It raises how strongly that memory is recalled later. Only when the memory changed what you did: a memory you only recalled, mentioned or restated doesn't count, and being relevant isn't enough. Never ask the owner whether a memory helped, and never call it just because the owner said thanks.",
    promptSnippet: "Record that a memory changed your answer (helped) or stopped a specific mistake (prevented)",
    parameters: FEEDBACK_PARAMETERS,
    execute: async (toolCallId, params) => {
      calls += 1;
      const call = { toolCallId, call: calls };
      const refuse = (reason: FeedbackReason) => {
        if (calls <= MEMORY_FEEDBACK_MAX_PER_TURN + 1) record("refused", { reason, ...call });
        return textResult(`Not recorded: ${FEEDBACK_REFUSAL[reason]}. Nothing changed.`, { outcome: "refused", reason });
      };
      if (calls > MEMORY_FEEDBACK_MAX_PER_TURN) return refuse("over_cap");
      const outcome = typeof params.outcome === "string" ? params.outcome.trim().toLowerCase() : "";
      if (outcome !== "helped" && outcome !== "prevented") return refuse("bad_outcome");
      const id = typeof params.memoryId === "string" ? params.memoryId.trim() : "";
      if (!id || id.length > 1024 || /[\u0000-\u001f]/.test(id)) return refuse("bad_id");
      let memory;
      try {
        memory = resolveWeightableMemories([id], { config, ...(deps.paths ? { paths: deps.paths } : {}) }).get(id);
      } catch {
        memory = undefined;
      }
      if (!memory || !mayWeighMemory(memory, ownerKey)) return refuse("unknown_memory");
      let result: ReturnType<typeof recordAgentFeedback>;
      try {
        result = recordAgentFeedback({ memory, outcome, conversationKey, ...(turnId ? { turnId } : {}), ...(id !== memory.memoryId ? { chunkId: id } : {}), ...(deps.paths ? { paths: deps.paths } : {}), ...(deps.now ? { now: deps.now() } : {}) });
      } catch (error) {
        console.warn(`[mindstone] the agent's memory feedback could not be recorded: ${error instanceof Error ? error.message : String(error)}`);
        return refuse("write_failed");
      }
      if (!result.applied) {
        record("capped", { feedback: outcome, memoryId: memory.memoryId, ...call });
        return textResult(`Already counted for memory ${memory.memoryId} in this conversation today; nothing changed.`, { outcome: "capped", memoryId: memory.memoryId });
      }
      record("applied", { feedback: outcome, memoryId: memory.memoryId, hits: result.fields.hits ?? 0, prevented: result.fields.prevented ?? 0, ...call });
      return textResult(`Recorded: ${outcome} for memory ${memory.memoryId}. Don't mention this to the owner unless they ask.`, { outcome: "applied", memoryId: memory.memoryId, feedback: outcome });
    },
  }];
}

// --- The automatic use check (opt-in) ---------------------------------------------------------------------------

export type WeightingTurn = {
  config: MindStoneConfig | undefined;
  /** The turn's agent store (#391): the weights it counts and the event it writes. Absent: the deps' paths. */
  paths?: MindStoneRuntimePaths;
  sessionKey: string;
  agentId: string;
  runId: string;
  userEntry: TranscriptEntry;
  assistantEntry: TranscriptEntry;
  /** Who the turn is for, from what the gateway trusts (weightingCallerKey), never from the session key. */
  callerKey: string;
  /** What auto-recall put in this turn's prompt (after the recall check). */
  injected: ReadonlyArray<Pick<MemoryHit, "id" | "chunkId" | "sourceId" | "kind" | "text" | "title" | "timestamp" | "metadata">>;
  source?: TranscriptEntry["source"];
  /** Data classification: skip (nothing sent), or the scope the decisions run in. Absent with classification off. */
  classification?: { skip?: string; scope?: ClassificationCallScope };
};

export type WeightingDeps = {
  decide: DecisionCall;
  appendEvent: AgentSaveAppendEvent;
  liveConfig?: () => MindStoneConfig | undefined;
  paths?: MindStoneRuntimePaths;
  /**
   * Runs a job in its agent store (#391 part b): drops it (undefined) when that store is a User agent that was removed,
   * and counts it as running there until it settles, so a removal waits for it. Absent: the job just runs.
   */
  inStore?: <T>(paths: MindStoneRuntimePaths | undefined, work: () => Promise<T>) => Promise<T | undefined>;
  now?: () => Date;
};

type MemoryResult = { memoryId: string; chunkId: string; outcome: WeightingOutcome | "capped" | "not_weightable" | "counted"; answers?: Record<string, { value: boolean; probability: number; certain: boolean }>; contradicted?: boolean };

/**
 * After an owner's reply, one turn at a time on a later tick, at most WEIGHTING_QUEUE_MAX waiting. Nothing runs unless
 * the check is on (in the config as it is when the turn's job starts) and its decision model is set and not refused.
 */
export class ExperientialWeightingQueue {
  readonly #deps: WeightingDeps;
  #tail: Promise<void> = Promise.resolve();
  #waiting = 0;
  #refusalRecorded: string | undefined;

  constructor(deps: WeightingDeps) {
    this.#deps = deps;
  }

  idle(): Promise<void> {
    return this.#tail;
  }

  /** The turn's agent store: its own paths, else the deps'. */
  #pathsOf(turn: WeightingTurn): MindStoneRuntimePaths | undefined {
    return turn.paths ?? this.#deps.paths;
  }

  /** Never throws, never waits. */
  enqueue(turn: WeightingTurn): void {
    const settings = experientialWeightingSettings(turn.config);
    if (!settings.on || !settings.decision || turn.injected.length === 0) return;
    if (turn.classification?.skip) {
      this.#record(turn, "skipped_classification", { model: settings.decisionModel, reason: turn.classification.skip });
      return;
    }
    if (this.#waiting >= WEIGHTING_QUEUE_MAX) {
      this.#record(turn, "skipped_queue", { model: settings.decisionModel });
      return;
    }
    this.#waiting += 1;
    this.#tail = this.#tail
      .then(async () => {
        await new Promise<void>((resolve) => setImmediate(resolve));
        const config = this.#deps.liveConfig ? this.#deps.liveConfig() : turn.config;
        const live = experientialWeightingSettings(config);
        if (!live.on || !live.decision) return;
        const scope = turn.classification?.scope;
        const run = () => (scope ? withClassificationScope(scope, () => this.#weigh({ ...turn, config }, live.decision!)) : this.#weigh({ ...turn, config }, live.decision!));
        await (this.#deps.inStore ? this.#deps.inStore(this.#pathsOf(turn), run) : run()); // use check job
      })
      .catch((error: unknown) => {
        console.warn(`[mindstone] the automatic use check failed: ${error instanceof Error ? error.message : String(error)}`);
      })
      .finally(() => {
        this.#waiting -= 1;
      });
  }

  #record(turn: WeightingTurn, outcome: string, detail: Record<string, unknown>): void {
    const counts = detail.counts as Record<string, number> | undefined;
    const base = outcome === "checked"
      ? `Use check: ${counts?.counted ?? 0} of ${counts?.memories ?? 0} injected memories counted as used${counts?.capped ? `, ${counts.capped} already counted today` : ""}${counts?.notWeightable ? `, ${counts.notWeightable} not weighable` : ""}.`
      : outcome === "refused"
        ? "Use check: the decision model is refused, so nothing was counted (see doctor)."
        : outcome === "skipped_classification"
          ? `Use check: skipped by data classification (${String(detail.reason ?? "not cleared")}); nothing was sent.`
          : outcome === "skipped_no_typed_text"
            ? "Use check: skipped (no typed words of the owner's own to ask with); nothing was counted."
            : `Use check: ${outcome.replace(/_/g, " ")}; nothing was counted.`;
    try {
      this.#deps.appendEvent({
        sessionKey: turn.sessionKey,
        agentId: turn.agentId,
        runId: turn.runId,
        source: turn.source,
        text: `${base} The decision model is not calibrated.`,
        metadata: {
          event: "memory_experiential_weighting",
          purpose: "experiential_weighting",
          outcome,
          turnId: turn.assistantEntry.id,
          definition: { name: EXPERIENTIAL_WEIGHTING_DEFINITION.name, version: EXPERIENTIAL_WEIGHTING_DEFINITION.version, hash: EXPERIENTIAL_WEIGHTING_DEFINITION.hash },
          calibrated: false,
          calibration: DECISION_NOT_CALIBRATED,
          ...detail,
        },
        ...(this.#pathsOf(turn) ? { paths: this.#pathsOf(turn) } : {}),
      });
    } catch (error) {
      console.warn(`[mindstone] the use check could not be recorded: ${error instanceof Error ? error.message : String(error)}`);
    }
  }

  async #weigh(turn: WeightingTurn, target: NonNullable<ReturnType<typeof experientialWeightingSettings>["decision"]>): Promise<void> {
    const started = Date.now();
    const quotable = quotableOwnerText(turn.userEntry.text ?? "", { standIns: AGENT_SAVE_STAND_INS });
    const ownerText = quotable.ok ? quotable.text.replace(/\n{3,}/g, "\n\n").trim() : "";
    if (!ownerText) {
      this.#record(turn, quotable.ok ? "skipped_no_typed_text" : "skipped_file_context_unparsed", { model: target.name });
      return;
    }
    const ownerKey = turn.callerKey;
    const conversationKey = weightingConversationKey(turn.sessionKey);
    const now = () => this.#deps.now?.() ?? new Date();
    // One per memory (its first injected chunk), in the prompt's order.
    const seen = new Set<string>();
    const hits = turn.injected.filter((hit) => {
      const id = hit.sourceId || hit.id;
      if (seen.has(id)) return false;
      seen.add(id);
      return true;
    });
    const resolved = resolveWeightableMemories(hits.map((hit) => hit.sourceId || hit.id), { config: turn.config, ...(this.#pathsOf(turn) ? { paths: this.#pathsOf(turn) } : {}) });
    const results: MemoryResult[] = [];
    const ask: typeof hits = [];
    let skippedPastMax = 0;
    for (const hit of hits) {
      const id = hit.sourceId || hit.id;
      const memory = resolved.get(id);
      if (!memory || !mayWeighMemory(memory, ownerKey)) {
        results.push({ memoryId: id, chunkId: hit.chunkId, outcome: "not_weightable" });
        continue;
      }
      // Already counted today in this conversation: nothing to ask (the cap would stop the bump anyway).
      if (useCapReached(memory.memoryId, conversationKey, { ...(this.#pathsOf(turn) ? { paths: this.#pathsOf(turn) } : {}), now: now() })) {
        results.push({ memoryId: memory.memoryId, chunkId: hit.chunkId, outcome: "capped" });
        continue;
      }
      if (ask.length >= WEIGHTING_MAX_MEMORIES) {
        // Past the most a turn asks about: not asked, nothing changes, counted on the event.
        skippedPastMax += 1;
        continue;
      }
      ask.push(hit);
    }
    let requests = 0;
    let refused: DecisionModelRefusedError | undefined;
    const answered = await weighInjectedMemories({
      ownerMessage: ownerText,
      reply: turn.assistantEntry.text ?? "",
      candidates: ask.map((hit) => ({ key: hit.chunkId, text: hit.text, label: recallCandidateLabel(hit) })),
      model: target.model,
      isRefusal: (error) => isClassificationRefusal(error) || error instanceof DecisionModelRefusedError,
      decide: async ({ state }) => {
        try {
          const run = await withUsagePurpose("experiential_weighting", () => this.#deps.decide({ target, definition: EXPERIENTIAL_WEIGHTING_DEFINITION, state, timeoutMs: WEIGHTING_DECISION_TIMEOUT_MS }));
          requests += run.requests;
          return run;
        } catch (error) {
          if (isClassificationRefusal(error)) {
            // Data classification: the decision model isn't cleared for this turn's data. No change, and the refusal is
            // cleared from the job's scope so nothing else reads it as the turn's own.
            const scope = currentClassificationScope();
            if (scope) scope.refused = undefined;
          }
          if (error instanceof DecisionModelRefusedError) refused = error;
          throw error;
        }
      },
    });
    for (const [index, answer] of answered.entries()) {
      const hit = ask[index]!;
      const memory = resolved.get(hit.sourceId || hit.id)!;
      const entry: MemoryResult = { memoryId: memory.memoryId, chunkId: hit.chunkId, outcome: answer.outcome, ...(answer.answers ? { answers: answer.answers } : {}), ...(answer.contradicted ? { contradicted: true } : {}) };
      if (answer.outcome === "used") {
        try {
          const use = recordAutomaticUse({ memory, reason: "decision_used_and_depended", conversationKey, turnId: turn.assistantEntry.id, chunkId: hit.chunkId, ...(answer.answers ? { answers: answer.answers } : {}), definitionHash: EXPERIENTIAL_WEIGHTING_DEFINITION.hash, ...(this.#pathsOf(turn) ? { paths: this.#pathsOf(turn) } : {}), now: now() });
          entry.outcome = use.applied ? "counted" : "capped";
        } catch (error) {
          console.warn(`[mindstone] a use the decision model found could not be recorded: ${error instanceof Error ? error.message : String(error)}`);
          entry.outcome = "error";
        }
      }
      results.push(entry);
    }
    if (refused && answered.every((a) => a.outcome === "refused" || a.outcome === "invalid")) {
      const key = `${target.name}|${refused.message}`;
      if (this.#refusalRecorded === key) return;
      this.#refusalRecorded = key;
      this.#record(turn, "refused", { model: target.name, error: redactSecrets(refused.message).slice(0, 300) });
      return;
    }
    const count = (outcome: MemoryResult["outcome"]) => results.filter((r) => r.outcome === outcome).length;
    this.#record(turn, "checked", {
      model: target.name,
      requests,
      durationMs: Date.now() - started,
      counts: {
        memories: results.length,
        counted: count("counted"),
        notUsed: count("not_used"),
        notDepended: count("not_depended"),
        uncertain: count("uncertain"),
        errors: count("error"),
        invalid: count("invalid"),
        refused: count("refused"),
        capped: count("capped"),
        notWeightable: count("not_weightable"),
        contradicted: results.filter((r) => r.contradicted).length,
        skippedPastMax,
      },
      // Ids, outcomes and answer labels only: never a memory's, the message's or the reply's text.
      memories: results.map((r) => ({ memoryId: r.memoryId, chunkId: r.chunkId, outcome: r.outcome, ...(r.answers ? { answers: r.answers } : {}), ...(r.contradicted ? { contradicted: true } : {}) })),
    });
  }
}

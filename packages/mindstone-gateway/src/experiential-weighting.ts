/**
 * Experiential weighting on the gateway (#188, #199 part 1): what writes the fields SCRI ranking reads (core's
 * experiential-weights.ts holds the stores, the cap and the log).
 *
 * Three sources, all deterministic code paths (never text a model wrote into a reply):
 * - A memory read: `mindstone_memory_read` opening a memory. On a turn the use check could judge (see below), the read
 *   is one of its candidates and counts only when the check finds it used and depended on; on any other turn, or when
 *   the check turns out not to run, a read is a use (hits +1, last_applied now). On by default
 *   (`memory.experientialWeighting.readCounts` false turns it off). The memory tools are offered on the owner's own
 *   unscoped turns only (memory-tools.ts).
 * - The agent's `memory_feedback` tool: helped (a use) or prevented (prevented +1, last_applied now). On by default
 *   (`memory.experientialWeighting.agentFeedback` false turns it off), offered only on the turns that get the agent's
 *   save tools (agentSaveTurnTrusted: the owner's own Console turn, not a connector's, a non-owner's, a tenant's, a
 *   scoped run's, a delegated child's, an edit or a regenerate).
 * - The automatic use check (on by default on a measured decision model's digest; `memory.experientialWeighting.enabled`
 *   true turns it on by hand, false off): after the reply, off the reply path, one decision per memory the turn showed
 *   the agent (auto-recall injected it, its search showed it, it read it); a certain yes to `used` and `depended`, not
 *   an echo of the owner's own words, is a use. A search hit doesn't count on its own.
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
  resolveWeightableMemories,
  useCapReached,
  MEASURED_DIGESTS,
  backgroundClassification,
  readModelDigest,
  useCheckNeedsDigest,
  useCheckRunFor,
  weighInjectedMemories,
  withClassificationScope,
  withUsagePurpose,
  type ClassificationCallScope,
  type MemoryHit,
  type MemoryToolDefinition,
  type MemoryToolResult,
  type MindStoneConfig,
  type MindStoneRuntimePaths,
  type ShownMemory,
  type ExperientialWeightingSettings,
  type TranscriptEntry,
  type TurnClassification,
  type MeasuredDigest,
  type WeightingOutcome,
  type WeightingVia,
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

// --- The automatic use check (on by default per measured decision model) ------------------------------------------

type CandidateHit = Pick<MemoryHit, "id" | "chunkId" | "sourceId" | "kind" | "text" | "title" | "timestamp" | "metadata">;
/** What the agent's memory tools showed in the turn, in order: a search's snippets, a read's document. */
export type WeightingShown = { via: "search" | "read"; memory: ShownMemory };
export type UseCheckCandidate = { memoryKey: string; hit: CandidateHit; via: WeightingVia };

/**
 * The memories a turn's use check asks about, one per memory (its id, else its chunk's), in order: what auto-recall
 * injected (in the prompt's order), then what the agent's search showed or it read, in the order it saw them. The
 * text asked with is the fullest the agent saw: a read's document, else the injected chunk, else the search snippet.
 * `search: false` leaves out a memory only a search showed (a digest measured for recall but not for search hits).
 */
export function useCheckCandidates(injected: ReadonlyArray<CandidateHit>, shown: ReadonlyArray<WeightingShown>, options: { search: boolean }): UseCheckCandidate[] {
  const order: string[] = [];
  const byKey = new Map<string, UseCheckCandidate>();
  const rank: Record<WeightingVia, number> = { read: 3, recall: 2, search: 1 };
  const offer = (hit: CandidateHit, via: WeightingVia) => {
    if (via === "search" && !options.search) return;
    const memoryKey = hit.sourceId || hit.id;
    const before = byKey.get(memoryKey);
    if (!before) {
      order.push(memoryKey);
      byKey.set(memoryKey, { memoryKey, hit, via });
    } else if (rank[via] > rank[before.via]) {
      byKey.set(memoryKey, { memoryKey, hit, via });
    }
  };
  for (const hit of injected) offer(hit, "recall");
  for (const entry of shown) offer(entry.memory, entry.via);
  return order.map((key) => byKey.get(key)!);
}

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
  injected: ReadonlyArray<CandidateHit>;
  /** What the agent's memory search showed and its reads opened this turn, in order. */
  shown?: ReadonlyArray<WeightingShown>;
  /**
   * The documents `mindstone_memory_read` opened that were not counted as a use when read, because the check could
   * run: they are judged here, or counted as a read when the check turns out not to run (switched off, or the
   * decision model's digest isn't a measured one or can't be read).
   */
  deferredReads?: ReadonlyArray<string>;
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
  /** How the decision model's /api/tags is asked for its digest (tests stand in a fetch). Absent: the global fetch. */
  fetchImpl?: typeof fetch;
  /** The measured table (unit tests stand one in through this constructor argument). Absent: the shared MEASURED_DIGESTS. */
  measuredTable?: readonly MeasuredDigest[];
  /**
   * The persisted in-flight markers (run-journal.ts): one per job, by its turnKey (`<runId>/<reply entry id>`), written
   * when the job starts and removed when its terminal event is written, so a run that ends with a job mid-flight leaves
   * its marker for the next start record. Absent: none.
   */
  inflight?: { start(turnKey: string, startedAt: number): void; end(turnKey: string): void };
};

/**
 * The classification a turn's use check job runs under (#324 PR 3): skipped above memory's level or above what the
 * decision model is cleared for, else the scope its calls run in; none with classification off or the check unable
 * to run. A check that may run by default gets it as one turned on by hand does (index.ts passes it to the queue).
 */
export function useCheckTurnClassification(input: { classified?: TurnClassification; settings: ExperientialWeightingSettings; sessionKey: string }): { skip?: string; scope?: ClassificationCallScope } | undefined {
  if (!input.classified || !input.settings.on) return undefined;
  return backgroundClassification({ classified: input.classified, models: [input.settings.decisionModel], purpose: "experiential_weighting", sessionKey: input.sessionKey, memoryCap: true });
}

type MemoryResult = { memoryId: string; chunkId: string; via: WeightingVia; outcome: WeightingOutcome | "capped" | "not_weightable" | "counted"; answers?: Record<string, { value: boolean; probability: number; certain: boolean }>; contradicted?: boolean };

/** How a job runs: on by default (a measured digest) or by hand, the digest it read, and whether search hits are asked. */
type WeighMode = { byDefault: boolean; digest?: string; search: boolean };

/**
 * Whether a turn is due a use check: the one definition. Due: the owner's own turn the check may judge (`ownerTurn`:
 * index.ts, the owner's unscoped turn from the Console or the chat APIs, not a delegated child's, typed by the owner
 * with no outside text), the check on in the turn's config (not switched off, a decision model set and not refused),
 * and at least one memory injected or shown by the memory tools. index.ts marks a due turn's reply (`useCheckDue` on
 * its assistant entry, which the trial's count script reads) and queues only due turns; the queue checks it again.
 * Every due turn ends in exactly one terminal use-check event (`terminal`: checked, skipped with its `skipReason`, or
 * error with its `errorClass`), except a User agent's turn whose store was removed before its job ran (the job is
 * dropped with the store).
 */
export function useCheckDue(input: { ownerTurn: boolean; settings: ExperientialWeightingSettings; injected: number; shown: number }): boolean {
  return input.ownerTurn && input.settings.on && Boolean(input.settings.decision) && (input.injected > 0 || input.shown > 0);
}

/** A due turn's key while its job is live. */
function terminalKey(turn: { sessionKey: string; runId: string; assistantEntry: { id: string } }): string {
  return `${turn.sessionKey}\u0000${turn.runId}\u0000${turn.assistantEntry.id}`;
}

/** A job's in-flight marker key (the run journal's turnKey): ids only. */
function inflightKey(turn: { runId: string; assistantEntry: { id: string } }): string {
  return `${turn.runId}/${turn.assistantEntry.id}`;
}

/** An error's class, as code names it (no message text): the constructor's name when it is a plain identifier. */
function errorClassOf(error: unknown): string {
  const name = error instanceof Error ? error.constructor?.name : undefined;
  return typeof name === "string" && /^[A-Za-z_$][A-Za-z0-9_$]{0,63}$/.test(name) ? name : error instanceof Error ? "Error" : "NonError";
}

/** The terminal kind of a use-check outcome, and a skip's reason: one place, so every event says which. */
function terminalOf(outcome: string): { terminal: "checked" | "skipped" | "error"; skipReason?: string } {
  if (outcome === "checked") return { terminal: "checked" };
  if (outcome.startsWith("skipped_")) return { terminal: "skipped", skipReason: outcome.slice("skipped_".length) };
  return { terminal: "error" };
}

/**
 * After an owner's reply, one turn at a time on a later tick, at most WEIGHTING_QUEUE_MAX live jobs and at most one
 * waiting per conversation (a newer turn's job supersedes one that hasn't started, which gives its place back at once
 * and records skipped_superseded). Nothing is asked unless the check may run (in the config as it is when the turn's
 * job starts: not switched off, a decision model set and not refused) and, on by default, the decision model's digest
 * (read from its Ollama's /api/tags as each job starts) is a measured one. Every due turn (useCheckDue) ends in exactly
 * one terminal event: checked; skipped (classification, no typed text, a file block it can't cut, the queue's cap,
 * superseded, switched off by the job's start, the digest unreadable or unmeasured); or error (a refused decision
 * model, a job that threw), with its error class only. When the check doesn't run, the turn's deferred reads count as
 * reads did before.
 */
export class ExperientialWeightingQueue {
  readonly #deps: WeightingDeps;
  #tail: Promise<void> = Promise.resolve();
  #waiting = 0;
  /** Per conversation, the job waiting to start (at most one; a newer turn's job supersedes it). */
  readonly #waitingByConversation = new Map<string, { superseded: boolean }>();
  /** Per live job (its turn's key): whether its terminal event is written, so a job that throws after one writes none. */
  readonly #terminalWritten = new Map<string, boolean>();
  /** Per live job (its turn's key): its turn, so a gateway that closes can end each one (closeForShutdown). */
  readonly #liveTurns = new Map<string, WeightingTurn>();
  /** Set by closeForShutdown: a job not started yet does nothing, and a running one records no further use. */
  #closed = false;

  constructor(deps: WeightingDeps) {
    this.#deps = deps;
  }

  idle(): Promise<void> {
    return this.#tail;
  }

  /**
   * The gateway is closing (index.ts, first in close()): each live job whose turn has no terminal event yet gets one,
   * skipped_shutdown, and its deferred reads are dropped (not counted). A job that then finishes inside the shutdown cap
   * writes no second event: its key is marked written, and a turn queued after it ends in skipped_shutdown too. Its
   * jobs' in-flight markers go with their events; the run journal's close record follows (run-journal.ts, endRun). A
   * crash or a kill (no close) leaves its live turns with none and a running job's marker, which the next start record
   * carries (inflightAtPriorEnd) and the trial's count script reads for its NO-EVENT turns.
   */
  closeForShutdown(): void {
    this.#closed = true;
    for (const [key, turn] of this.#liveTurns) {
      if (this.#terminalWritten.get(key) !== true) this.#record(turn, "skipped_shutdown", {});
    }
  }

  /** The live jobs (running or waiting) the cap counts; superseded ones aren't. Read only, for the smoke's rows. */
  get liveJobs(): number {
    return this.#waiting;
  }

  /** The turn's agent store: its own paths, else the deps'. */
  #pathsOf(turn: WeightingTurn): MindStoneRuntimePaths | undefined {
    return turn.paths ?? this.#deps.paths;
  }

  /** The turn's deferred reads, counted as a read is when the check doesn't judge them. Returns how many counted. */
  #countDeferredReads(turn: WeightingTurn, config: MindStoneConfig | undefined): number {
    let counted = 0;
    const turnId = turn.userEntry.id;
    for (const documentId of turn.deferredReads ?? []) {
      const outcome = countMemoryRead({ config, sessionKey: turn.sessionKey, callerKey: turn.callerKey, documentId, ...(turnId ? { turnId } : {}), ...(this.#pathsOf(turn) ? { paths: this.#pathsOf(turn) } : {}), ...(this.#deps.now ? { now: this.#deps.now() } : {}) });
      if (outcome === "counted") counted += 1;
    }
    return counted;
  }

  /** Doesn't throw or wait. */
  enqueue(turn: WeightingTurn): void {
    const settings = experientialWeightingSettings(turn.config);
    // Not due (useCheckDue, the one definition; index.ts queues only due turns): no event, the reads count as reads.
    if (!useCheckDue({ ownerTurn: true, settings, injected: turn.injected.length, shown: turn.shown?.length ?? 0 })) {
      this.#countDeferredReads(turn, turn.config);
      return;
    }
    // The gateway is closing: this due turn won't run. It ends now, before the process can exit, not behind a job still
    // running in the chain (its reads are dropped).
    if (this.#closed) {
      this.#record(turn, "skipped_shutdown", {});
      return;
    }
    // On by hand, a classification skip is recorded now; on by default, only once the digest shows the check runs.
    if (turn.classification?.skip && !settings.byDefault) {
      this.#record(turn, "skipped_classification", { model: settings.decisionModel, reason: turn.classification.skip });
      return;
    }
    // At most one job per conversation waits (and one job runs at a time in all): a newer turn's job takes the place of
    // the same conversation's job that hasn't started, so a slow decision model can't pile up one conversation's turns.
    // The cap counts live jobs only: a superseded job gives its place back at once (its link in the chain only counts
    // its reads and records skipped_superseded), so a newer turn of a conversation with a waiting job always fits.
    const conversation = weightingConversationKey(turn.sessionKey);
    const earlier = this.#waitingByConversation.get(conversation);
    if (this.#waiting >= WEIGHTING_QUEUE_MAX && !earlier) {
      this.#record(turn, "skipped_queue", { model: settings.decisionModel });
      return;
    }
    if (earlier && !earlier.superseded) {
      earlier.superseded = true;
      this.#waiting -= 1; // the superseded job's place, given back now
    }
    const slot = { superseded: false };
    this.#waitingByConversation.set(conversation, slot);
    this.#waiting += 1;
    this.#terminalWritten.set(terminalKey(turn), false);
    this.#liveTurns.set(terminalKey(turn), turn);
    this.#tail = this.#tail
      .then(async () => {
        await new Promise<void>((resolve) => setImmediate(resolve));
        if (this.#waitingByConversation.get(conversation) === slot) this.#waitingByConversation.delete(conversation);
        // The gateway closed before this job started: its reads are dropped, and its turn ends in skipped_shutdown (written
        // by closeForShutdown; here only as a guard, since a turn queued after the close ends in enqueue).
        if (this.#closed) {
          this.#record(turn, "skipped_shutdown", {});
          return;
        }
        const config = this.#deps.liveConfig ? this.#deps.liveConfig() : turn.config;
        if (slot.superseded) {
          // A newer turn of this conversation was queued before this job started: its check runs instead. This turn's
          // reads count as reads, as when the check doesn't run; nothing is sent.
          this.#countDeferredReads(turn, config);
          this.#record(turn, "skipped_superseded", { model: settings.decisionModel });
          return;
        }
        // The job starts: its in-flight marker, removed when its terminal event is written.
        this.#deps.inflight?.start(inflightKey(turn), (this.#deps.now?.() ?? new Date()).getTime());
        const job = async (): Promise<void> => {
          const live = experientialWeightingSettings(config);
          if (!live.on || !live.decision) {
            // Switched off (or its decision model cleared or refused) between the reply and the job's start.
            this.#countDeferredReads(turn, config);
            this.#record(turn, "skipped_switched_off", { model: settings.decisionModel });
            return;
          }
          const table = this.#deps.measuredTable ?? MEASURED_DIGESTS;
          // The digest, read as each job starts (a tag pulled since the last turn is seen at once); not asked for on by
          // default while nothing is measured, since nothing can pass.
          const reading = useCheckNeedsDigest(live, table)
            ? await readModelDigest(live.decision, this.#deps.fetchImpl ? { fetchImpl: this.#deps.fetchImpl } : {})
            : undefined;
          // Off by default on a digest that isn't measured (or can't be read): as with the switch off, the reads count.
          const decision = useCheckRunFor(live, reading, table);
          if (!decision.run) {
            this.#countDeferredReads(turn, config);
            // Ids only: the digest's first 12 hex when one was read, never the reader's error text.
            const readDigest = reading?.ok && !reading.remote ? { digest: reading.digest.slice(0, 12) } : {};
            this.#record(turn, decision.why === "digest_unreadable" ? "skipped_digest_unreadable" : "skipped_digest_unmeasured", { model: live.decision.name, byDefault: true, ...readDigest });
            return;
          }
          if (decision.byDefault && turn.classification?.skip) {
            // The check would run, but data classification skips this turn: nothing is sent (the digest read sent none of it).
            this.#record(turn, "skipped_classification", { model: live.decision.name, reason: turn.classification.skip, byDefault: true, ...(decision.digest ? { digest: decision.digest.slice(0, 12) } : {}) });
            return;
          }
          const mode: WeighMode = { byDefault: decision.byDefault, ...(decision.digest ? { digest: decision.digest } : {}), search: decision.search };
          const scope = turn.classification?.scope;
          await (scope ? withClassificationScope(scope, () => this.#weigh({ ...turn, config }, live.decision!, mode)) : this.#weigh({ ...turn, config }, live.decision!, mode));
        };
        await (this.#deps.inStore ? this.#deps.inStore(this.#pathsOf(turn), job) : job()); // use check job
      })
      .catch((error: unknown) => {
        console.warn(`[mindstone] the automatic use check failed: ${error instanceof Error ? error.message : String(error)}`);
        // The turn's terminal event, unless one was written before the throw: the error's class only, no message.
        if (this.#terminalWritten.get(terminalKey(turn)) !== true) this.#record(turn, "error", { model: settings.decisionModel, errorClass: errorClassOf(error) });
      })
      .finally(() => {
        this.#terminalWritten.delete(terminalKey(turn));
        this.#liveTurns.delete(terminalKey(turn));
        // A job dropped with its removed store wrote no terminal event: its marker goes too.
        this.#deps.inflight?.end(inflightKey(turn));
        // A superseded job gave its place back when it was superseded.
        if (!slot.superseded) this.#waiting -= 1;
      });
  }

  #record(turn: WeightingTurn, outcome: string, detail: Record<string, unknown>): void {
    const key = terminalKey(turn);
    // A live job's terminal event is written once: after closeForShutdown wrote it, the job's own end writes nothing.
    if (this.#terminalWritten.get(key) === true) return;
    const live = this.#terminalWritten.has(key);
    if (live) this.#terminalWritten.set(key, true);
    const counts = detail.counts as Record<string, number> | undefined;
    const base = outcome === "checked"
      ? `Use check: ${counts?.counted ?? 0} of ${counts?.memories ?? 0} memories the turn showed the agent counted as used${counts?.capped ? `, ${counts.capped} already counted today` : ""}${counts?.notWeightable ? `, ${counts.notWeightable} not weighable` : ""}.`
      : outcome === "refused"
        ? "Use check: the decision model is refused, so nothing was counted (see doctor)."
        : outcome === "skipped_classification"
          ? `Use check: skipped by data classification (${String(detail.reason ?? "not cleared")}); nothing was sent.`
          : outcome === "skipped_no_typed_text"
            ? "Use check: skipped (no typed words of the owner's own to ask with); nothing was counted."
            : outcome === "error"
              ? `Use check: the job failed (${String(detail.errorClass ?? "Error")}); nothing was counted.`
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
          ...terminalOf(outcome),
          turnId: turn.assistantEntry.id,
          definition: { name: EXPERIENTIAL_WEIGHTING_DEFINITION.name, version: EXPERIENTIAL_WEIGHTING_DEFINITION.version, hash: EXPERIENTIAL_WEIGHTING_DEFINITION.hash },
          calibrated: false,
          calibration: DECISION_NOT_CALIBRATED,
          ...detail,
        },
        ...(this.#pathsOf(turn) ? { paths: this.#pathsOf(turn) } : {}),
      });
      // The live job's terminal event is written: its in-flight marker goes.
      if (live) this.#deps.inflight?.end(inflightKey(turn));
    } catch (error) {
      console.warn(`[mindstone] the use check could not be recorded: ${error instanceof Error ? error.message : String(error)}`);
    }
  }

  async #weigh(turn: WeightingTurn, target: NonNullable<ReturnType<typeof experientialWeightingSettings>["decision"]>, mode: WeighMode): Promise<void> {
    const started = Date.now();
    const modeDetail = { byDefault: mode.byDefault, ...(mode.digest ? { digest: mode.digest.slice(0, 12) } : {}) };
    const quotable = quotableOwnerText(turn.userEntry.text ?? "", { standIns: AGENT_SAVE_STAND_INS });
    const ownerText = quotable.ok ? quotable.text.replace(/\n{3,}/g, "\n\n").trim() : "";
    if (!ownerText) {
      this.#record(turn, quotable.ok ? "skipped_no_typed_text" : "skipped_file_context_unparsed", { model: target.name, ...modeDetail });
      return;
    }
    const ownerKey = turn.callerKey;
    const conversationKey = weightingConversationKey(turn.sessionKey);
    const now = () => this.#deps.now?.() ?? new Date();
    // One per memory, injected first, then what the agent's search showed or it read (useCheckCandidates).
    const candidates = useCheckCandidates(turn.injected, turn.shown ?? [], { search: mode.search });
    const searchNotAsked = mode.search ? 0 : useCheckCandidates(turn.injected, turn.shown ?? [], { search: true }).length - candidates.length;
    const resolved = resolveWeightableMemories(candidates.map((c) => c.memoryKey), { config: turn.config, ...(this.#pathsOf(turn) ? { paths: this.#pathsOf(turn) } : {}) });
    const results: MemoryResult[] = [];
    const ask: UseCheckCandidate[] = [];
    let skippedPastMax = 0;
    for (const candidate of candidates) {
      const { hit, via } = candidate;
      const memory = resolved.get(candidate.memoryKey);
      if (!memory || !mayWeighMemory(memory, ownerKey)) {
        results.push({ memoryId: candidate.memoryKey, chunkId: hit.chunkId, via, outcome: "not_weightable" });
        continue;
      }
      // Already counted today in this conversation: nothing to ask (the cap would stop the bump anyway).
      if (useCapReached(memory.memoryId, conversationKey, { ...(this.#pathsOf(turn) ? { paths: this.#pathsOf(turn) } : {}), now: now() })) {
        results.push({ memoryId: memory.memoryId, chunkId: hit.chunkId, via, outcome: "capped" });
        continue;
      }
      if (ask.length >= WEIGHTING_MAX_MEMORIES) {
        // Past the most a turn asks about: not asked, nothing changes, counted on the event.
        skippedPastMax += 1;
        continue;
      }
      ask.push(candidate);
    }
    let requests = 0;
    let timeouts = 0;
    let refused: DecisionModelRefusedError | undefined;
    const answered = await weighInjectedMemories({
      ownerMessage: ownerText,
      reply: turn.assistantEntry.text ?? "",
      candidates: ask.map(({ hit, via }) => ({ key: hit.chunkId, text: hit.text, label: recallCandidateLabel(hit), via })),
      model: target.model,
      isRefusal: (error) => isClassificationRefusal(error) || error instanceof DecisionModelRefusedError,
      decide: async ({ state }) => {
        try {
          const run = await withUsagePurpose("experiential_weighting", () => this.#deps.decide({ target, definition: EXPERIENTIAL_WEIGHTING_DEFINITION, state, timeoutMs: WEIGHTING_DECISION_TIMEOUT_MS }));
          requests += run.requests;
          return run;
        } catch (error) {
          // A request whose deadline (WEIGHTING_DECISION_TIMEOUT_MS) ran out: an error like any other, counted apart too.
          if ((error as { timedOut?: unknown } | null)?.timedOut === true) timeouts += 1;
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
    // The gateway closed while this job ran: its turn already has its terminal event (skipped_shutdown); no use is
    // recorded after it.
    if (this.#closed) return;
    for (const [index, answer] of answered.entries()) {
      const { hit, via, memoryKey } = ask[index]!;
      const memory = resolved.get(memoryKey)!;
      const entry: MemoryResult = { memoryId: memory.memoryId, chunkId: hit.chunkId, via, outcome: answer.outcome, ...(answer.answers ? { answers: answer.answers } : {}), ...(answer.contradicted ? { contradicted: true } : {}) };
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
      // Every turn's own terminal event: an error, by its class only (doctor says why the model is refused).
      this.#record(turn, "refused", { model: target.name, ...modeDetail, errorClass: errorClassOf(refused) });
      return;
    }
    const count = (outcome: MemoryResult["outcome"]) => results.filter((r) => r.outcome === outcome).length;
    this.#record(turn, "checked", {
      model: target.name,
      ...modeDetail,
      requests,
      durationMs: Date.now() - started,
      counts: {
        memories: results.length,
        counted: count("counted"),
        notUsed: count("not_used"),
        notDepended: count("not_depended"),
        echo: count("echo"),
        uncertain: count("uncertain"),
        errors: count("error"),
        timeouts,
        invalid: count("invalid"),
        refused: count("refused"),
        capped: count("capped"),
        notWeightable: count("not_weightable"),
        contradicted: results.filter((r) => r.contradicted).length,
        skippedPastMax,
        searchNotAsked,
      },
      // Ids, where the agent saw each, outcomes and answer labels only: no memory's, message's or reply's text.
      memories: results.map((r) => ({ memoryId: r.memoryId, chunkId: r.chunkId, via: r.via, outcome: r.outcome, ...(r.answers ? { answers: r.answers } : {}), ...(r.contradicted ? { contradicted: true } : {}) })),
    });
  }
}

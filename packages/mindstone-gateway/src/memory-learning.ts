/**
 * Learning from the owner's turns (#317 phase 2, PR 1): the queue that runs after a reply.
 *
 * - Which turns: the owner's own, unscoped, on the pi-session route, never a delegated child's
 *   (memoryLearningEligible). A Console user's, a connector stranger's, a tenant's or any scoped
 *   run's turn makes no decision call at all.
 * - When: after the reply, never ahead of it. Turns are queued one at a time on a later tick
 *   (as the recall index is), at most LEARNING_QUEUE_MAX waiting; a turn past that is skipped.
 * - The decision: typed questions (core's MEMORY_DECISION_DEFINITION) answered by the decision model
 *   (`routing.backgroundDecisionModel`, a decision model such as tev1 on a local Ollama provider) over
 *   /v1/systemone, through the gateway's DecisionModelGate. An answer below its band is uncertain and keeps
 *   nothing; the trust rules (the owner's message as the only source) are code. A refused model (a chat
 *   model, cloud or remote, no /v1/systemone) keeps learning off. The bands are not calibrated, and every
 *   record says so.
 * - The writer: only when the decision keeps something; `routing.backgroundWriterModel`, else the
 *   model that answered the turn (a chat model; the decision model can't write). Its text is masked and
 *   saved as a memory file with its provenance, indexed at once through the one indexing entry point.
 * - Failures: a call that fails (the model missing, an error, a timeout) is not retried; decisions
 *   pause for a while that doubles with each failure in a row (LEARNING_BACKOFF_*), and a turn in
 *   that pause makes no call. No loop: nothing here ever calls again on its own.
 * - The record: one `memory_decision` event in the turn's transcript, with the decision, the answers
 *   (values and probabilities), the Definition's name, version and hash, "not calibrated", the model ids,
 *   how long each call took and its purpose (and the usage ledger, #323, counts each request). It never
 *   holds the models' prose.
 */
import type { ClassificationCallScope, MindStoneConfig, TranscriptEntry } from "@mindstone-agent/core";
import { isClassificationRefusal, withClassificationScope } from "@mindstone-agent/core";
import {
  DECISION_NOT_CALIBRATED,
  DecisionError,
  LEARNING_MAX_RECALLED_IDS,
  MEMORY_DECISION_DEFINITION,
  decisionAnswersRecord,
  firstOllamaProvider,
  learningDigestStatus,
  learningSuggestedModel,
  learningUnsupportedFix,
  measuredDigestStatusText,
  memoryConversationLabel,
  memoryDecisionFromRun,
  memoryDecisionStateWithinLimits,
  memoryLearningSettings,
  memoryWriterPrompt,
  memoryWriterSystemPrompt,
  ollamaBaseUrl,
  ollamaTagNames,
  probeDecisionModel,
  readIsolatedModelsConfig,
  resolveAgentModelId,
  suggestedDecisionTag,
  writeLearnedMemory,
  cleanLearnedMemoryText,
  redactSecrets,
  withUsagePurpose,
  type DecisionModelTarget,
  type LearnedMemoryKind,
  type MeasuredDigestStatus,
  type MemoryDecision,
  type MindStoneRuntimePaths,
} from "@mindstone-agent/core";
import { DecisionModelRefusedError, type DecideResult, type DecisionCall } from "./decision-model.js";
import { PiMindStoneProvider } from "./pi-provider.js";
import { ownerWordsForDecision } from "./owner-words.js";

// Warm timeouts: off the reply path and one turn at a time, so a slow local model (#317 UAT: a loaded
// 26B Ollama model took over 20 s for one decision) gets room rather than losing the turn.
export const LEARNING_DECISION_TIMEOUT_MS = 60_000;
export const LEARNING_WRITER_TIMEOUT_MS = 60_000;
/**
 * A model's first call, its first after a failure, and its first after 4 minutes without an answer
 * (under Ollama's default 5-minute keep-alive) may wait while a local model loads (#317 UAT: a 26B
 * Ollama model missed 20 s cold), so it gets this long instead.
 */
export const LEARNING_COLD_TIMEOUT_MS = 120_000;
export const LEARNING_WARM_FOR_MS = 4 * 60_000;
export const LEARNING_WRITER_MAX_TOKENS = 1024;
export const LEARNING_QUEUE_MAX = 16;
export const LEARNING_BACKOFF_BASE_MS = 30_000;
export const LEARNING_BACKOFF_MAX_MS = 30 * 60_000;
/** The most kinds one turn writes (one writer call each); a kind past it is recorded as `skipped_cap`. */
export const LEARNING_MAX_KINDS_PER_TURN = 3;

export type BackgroundCall = (input: {
  config: MindStoneConfig | undefined;
  model: string;
  system: string;
  user: string;
  maxTokens: number;
  timeoutMs: number;
  jsonSchema?: { name: string; schema: Record<string, unknown> };
}) => Promise<{ text: string; model: string; usage?: unknown; structured: boolean }>;

export type LearningTurn = {
  config: MindStoneConfig | undefined;
  /** The turn's agent store (#391): where the learned memory is written, indexed and the decision recorded. Absent: the default store. */
  paths?: MindStoneRuntimePaths;
  sessionKey: string;
  agentId: string;
  runId: string;
  /** The owner's message this turn answered, and the reply as stored. */
  userEntry: TranscriptEntry;
  assistantEntry: TranscriptEntry;
  /** Ids of the memories recall put in this turn's prompt. */
  recalledMemoryIds: string[];
  /** The model the turn actually ran on (the route result's), when known: the writer when no background writer is set. */
  chatModel?: string;
  source?: TranscriptEntry["source"];
  /**
   * Data classification (#324 PR 3, §3.4 M8): `skip` when the turn's level is above memory.maxLevel or
   * above what the decision model or the writer is cleared for (nothing is sent); otherwise the scope
   * the writer's model call runs in. Absent with classification off.
   */
  classification?: { skip?: string; scope?: ClassificationCallScope };
};

export type LearningDeps = {
  /** The writer's call (a chat model). */
  call: BackgroundCall;
  /** The decision: a Definition run on the decision model (DecisionModelGate.decide). */
  decide: DecisionCall;
  /** Appends an event to the turn's transcript. */
  appendEvent: (input: { sessionKey: string; agentId: string; runId: string; source?: TranscriptEntry["source"]; text: string; metadata: Record<string, unknown>; paths?: MindStoneRuntimePaths }) => void;
  /** Indexes memory files just written (the one indexing entry point), in the turn's agent store. */
  indexWritten: (config: MindStoneConfig | undefined, paths?: MindStoneRuntimePaths) => void;
  /** The config as it is when the decision runs (the gateway's loader); absent: the turn's. */
  liveConfig?: () => MindStoneConfig | undefined;
  /**
   * Runs a job in its agent store (#391 part b): drops it (undefined) when that store is a User agent that was removed,
   * and counts it as running there until it settles, so a removal waits for it. Absent: the job just runs.
   */
  inStore?: <T>(paths: MindStoneRuntimePaths | undefined, work: () => Promise<T>) => Promise<T | undefined>;
  now?: () => number;
  /**
   * Reads a decision model's digest status for learning, uncached (the gateway: core's learningDigestStatus, the shared
   * digest reader against the measured-digest table). Required, so no caller learns without it. The queue reads it
   * before every decision, sharing a read already in flight for the same server and model.
   */
  digestStatus: (target: { baseUrl: string; model: string }) => Promise<MeasuredDigestStatus>;
};

/**
 * Whether a turn may be learned from: the owner's own (audience owner), unscoped, on the pi-session
 * route, not a delegated child's (its message is the asking agent's, not the owner's words).
 */
export function memoryLearningEligible(input: { mode: string; audience: string; scope?: Record<string, string>; delegateChild: boolean }): boolean {
  // A User agent's own owner too (#391), on that agent's own store: its own memory (design §5.3).
  return input.mode === "pi-session" && (input.audience === "owner" || input.audience === "agent_owner") && !input.scope && !input.delegateChild;
}

/**
 * Where a turn may be learned from: the Console and the gateway's own chat APIs (OpenAI-compatible,
 * REST, RPC). A connector turn (Telegram, Slack, Discord, email, Synapse) is not: a forward, a quote or
 * an envelope can carry someone else's words as the owner's message, and not every adapter can tell
 * (#317 review round 2). An allowlist, so a new adapter is not learned from until it is added here.
 */
const LEARNING_SUBSTRATES: ReadonlySet<string> = new Set(["openai", "gateway-rest", "gateway-rpc"]);
export function learningSourceAllowed(source: { substrate?: string } | undefined): boolean {
  return typeof source?.substrate === "string" && LEARNING_SUBSTRATES.has(source.substrate);
}

/** From a pi-session route result: whether the turn rewound the conversation (an edit or a regenerate that took turns back). */
export function learningTurnSignals(raw: unknown): { rewound: boolean } {
  const pi = (raw as { piSession?: { rewind?: unknown } } | undefined)?.piSession;
  return { rewound: pi?.rewind !== undefined };
}

/**
 * Whether the turn carries someone else's words as the owner's message, so nothing is learned from it:
 * a message marked `sensitiveSource` (an email: its envelope holds the thread and a forwarded body),
 * or a turn with a connector's quoted history (`connector_context`, written just before the message).
 */
export function learningTurnHasOutsideText(entries: TranscriptEntry[], userEntry: TranscriptEntry): boolean {
  if (userEntry.metadata?.sensitiveSource) return true;
  const at = entries.findIndex((entry) => entry.id === userEntry.id);
  for (let i = (at < 0 ? entries.length : at) - 1; i >= 0; i -= 1) {
    const entry = entries[i]!;
    if (entry.role === "user" || entry.role === "assistant") break;
    if (entry.role === "event" && entry.metadata?.event === "connector_context") return true;
  }
  return false;
}

type Outcome = "kept" | "none" | "invalid" | "uncertain" | "not_owner" | "conversation_only" | "refused" | "failed" | "no_writer" | "writer_failed" | "writer_empty" | "write_failed" | "skipped_backoff" | "skipped_queue" | "skipped_classification" | "skipped_owner_words" | "skipped_unsupported_model";
/** What happened to one kind a decision kept. */
type KindOutcome = "kept" | "writer_empty" | "writer_failed" | "write_failed" | "skipped_classification" | "skipped_cap" | "not_run";
type KindRecord = MemoryDecision & { keep: LearnedMemoryKind; outcome: KindOutcome; learnedId?: string; writer?: Record<string, unknown> };

/** What a decision error says in the record: its kind and message, masked and bounded (never the request's text). */
export function decisionErrorText(error: unknown): string {
  const message = error instanceof Error ? error.message : String(error);
  return redactSecrets(error instanceof DecisionError ? `${error.kind}: ${message}` : message).slice(0, 300);
}

/**
 * The learning status routes' words for a digest status (the Console shows them): `support` measured, unsupported,
 * not_measured, unreadable, or not_checked (learning hasn't read it yet); the digest's first 12 hex when known; the
 * measured models; the reason when unreadable; when it was read (`checkedAt`); the model a person can switch to; and,
 * when learning doesn't run on the model, `fix`: doctor's and the skip event's fix text (learningUnsupportedFix, the one
 * source of it), which never tells a person to set the model already set.
 */
export function learningSupportBody(status: MeasuredDigestStatus | undefined, at?: number, decision?: { providerId: string; model: string }): Record<string, unknown> {
  const suggested = learningSuggestedModel();
  const fix = status && status.state !== "measured" && decision ? learningUnsupportedFix(decision, status)?.text : undefined;
  return {
    support: status?.state ?? "not_checked",
    ...(status?.state === "measured" || status?.state === "unsupported" ? { digest: status.digest.slice(0, 12) } : {}),
    ...(status?.state === "unsupported" ? { measured: status.measured } : {}),
    ...(status?.state === "unreadable" ? { reason: redactSecrets(status.reason).slice(0, 300) } : {}),
    ...(status && at !== undefined ? { checkedAt: new Date(at).toISOString() } : {}),
    ...(suggested ? { suggested } : {}),
    ...(fix ? { fix } : {}),
  };
}

/** Learning's measured-digest check refused the decision model (its digest status says why); nothing was sent. */
export class LearningUnsupportedModelError extends Error {
  readonly status: MeasuredDigestStatus;
  constructor(status: MeasuredDigestStatus) {
    super(`the decision model's digest status for learning is ${status.state}`);
    this.name = "LearningUnsupportedModelError";
    this.status = status;
  }
}

export class MemoryLearningQueue {
  readonly #deps: LearningDeps;
  #tail: Promise<void> = Promise.resolve();
  #waiting = 0;
  #failures = 0;
  #pausedUntil = 0;
  /** When each model last answered: a model not heard from recently gets the cold timeout. */
  readonly #lastAnswered = new Map<string, number>();
  /** The refusal last recorded: a refused model is recorded once, not on every turn. */
  #refusalRecorded: string | undefined;
  /**
   * Each decision model's last digest status for learning (measured, unsupported, not measured, unreadable), keyed by its
   * server and tag, with when it was read: for the learned-memory route and doctor to show. Learning never reuses it: the
   * digest is read before every decision (a re-pull can change it under the same tag), and no read, a failed one
   * included, is reused for a decision.
   */
  readonly #lastRead = new Map<string, { status: MeasuredDigestStatus; at: number }>();
  /** A digest read in flight, per server and tag: callers at the same moment share it; none is reused once it is done. */
  readonly #reading = new Map<string, Promise<MeasuredDigestStatus>>();
  /** The unsupported status last recorded: recorded once per model, state and digest, not on every turn. */
  #unsupportedRecorded: string | undefined;

  constructor(deps: LearningDeps) {
    this.#deps = deps;
  }

  #now(): number {
    return this.#deps.now?.() ?? Date.now();
  }

  #timeout(model: string, warmMs: number): number {
    const last = this.#lastAnswered.get(model);
    return last !== undefined && this.#now() - last < LEARNING_WARM_FOR_MS ? warmMs : LEARNING_COLD_TIMEOUT_MS;
  }

  /** Never throws and never waits: the turn's reply goes out whatever happens here. */
  enqueue(turn: LearningTurn): void {
    const settings = memoryLearningSettings(turn.config);
    if (!settings.on || !settings.decisionModel || !settings.decision) return;
    // Data classification: a turn the decision model, the writer or memory isn't cleared for is never sent.
    if (turn.classification?.skip) {
      this.#record(turn, "skipped_classification", { model: settings.decisionModel, reason: turn.classification.skip });
      return;
    }
    if (this.#waiting >= LEARNING_QUEUE_MAX) {
      this.#record(turn, "skipped_queue", { model: settings.decisionModel, error: `${LEARNING_QUEUE_MAX} turns already wait for a decision` });
      return;
    }
    this.#waiting += 1;
    this.#tail = this.#tail
      .then(async () => {
        await new Promise<void>((resolve) => setImmediate(resolve));
        // Settings as they are now, not when the turn was queued: learning turned off since means no call.
        const config = this.#deps.liveConfig ? this.#deps.liveConfig() : turn.config;
        const live = memoryLearningSettings(config);
        if (!live.on || !live.decisionModel || !live.decision) return;
        // The writer's call runs in the turn's classification scope (not the turn's own, which has closed).
        const scope = turn.classification?.scope;
        const run = () => (scope ? withClassificationScope(scope, () => this.#learn({ ...turn, config }, live.decision!, live.writerModel)) : this.#learn({ ...turn, config }, live.decision!, live.writerModel));
        await (this.#deps.inStore ? this.#deps.inStore(turn.paths, run) : run()); // learning job
      })
      .catch((error: unknown) => {
        console.warn(`[mindstone] learning from a turn failed: ${error instanceof Error ? error.message : String(error)}`);
      })
      .finally(() => {
        this.#waiting -= 1;
      });
  }

  /** One more failure in a row: the pause (30 s, doubling, at most 30 min) starts now. */
  #failed(): number {
    this.#failures += 1;
    const pause = Math.min(LEARNING_BACKOFF_MAX_MS, LEARNING_BACKOFF_BASE_MS * 2 ** (this.#failures - 1));
    this.#pausedUntil = this.#now() + pause;
    return pause;
  }

  /** Resolves when every queued turn is done (tests and shutdown). */
  idle(): Promise<void> {
    return this.#tail;
  }

  #record(turn: LearningTurn, outcome: Outcome, detail: Record<string, unknown>): void {
    const decision = detail.decision as MemoryDecision | undefined;
    const kinds = (list: unknown, which?: KindOutcome) => (Array.isArray(list) ? list : [])
      .filter((entry) => !which || (entry as KindRecord).outcome === which)
      .map((entry) => (typeof entry === "string" ? entry : String((entry as KindRecord).keep)));
    const withArticle = (kind: string) => `${/^[aeiou]/.test(kind) ? "an" : "a"} ${kind.replace("_", " ")}`;
    const named = (list: string[], joiner = "and") => (list.length <= 1 ? list.join("") : `${list.slice(0, -1).join(", ")} ${joiner} ${list[list.length - 1]}`);
    const keptKinds = kinds(detail.decisions, "kept");
    const droppedKinds = kinds(detail.dropped);
    const notWritten = (Array.isArray(detail.decisions) ? (detail.decisions as KindRecord[]) : []).filter((r) => r.outcome !== "kept").map((r) => `${withArticle(String(r.keep))} (${r.outcome.replace("_", " ")})`);
    const base = outcome === "kept" && keptKinds.length
      ? `Memory decision: kept ${named(keptKinds.map(withArticle))} (importance ${decision ? decision.importance.toFixed(2) : "?"}).${droppedKinds.length ? ` Left out as meant only for this conversation: ${named(droppedKinds.map(withArticle))}.` : ""}${notWritten.length ? ` Not written: ${named(notWritten)}.` : ""}`
      : outcome === "skipped_owner_words"
        ? `Memory decision: skipped; ${detail.reason === "file_context_unparsed" ? "an attached file's text couldn't be told apart from what the owner typed" : "the message held no words the owner typed (quoted lines and attached files are left out)"}, so nothing was asked.`
      : outcome === "none"
        ? "Memory decision: nothing to keep."
        : outcome === "invalid"
          ? "Memory decision: the request was refused locally (it broke the decision protocol's limits), so it was not sent and nothing was kept."
          : outcome === "uncertain"
          ? "Memory decision: the decision model was unsure, so nothing was kept."
          : outcome === "conversation_only"
            ? `Memory decision: the owner's instruction is meant only for this conversation, so no ${droppedKinds.length ? named(droppedKinds.map((k) => k.replace("_", " ")), "or") : String(detail.kind ?? "instruction")} was kept (the working note keeps it).`
          : outcome === "not_owner"
            ? "Memory decision: only the reply said it, not the owner's message, so nothing was kept."
            : outcome === "refused"
              ? "Memory decision: the decision model is refused, so learning stays off until it is fixed (see doctor)."
              : outcome === "no_writer"
                ? "Memory decision: no chat model was known to write the memory, so nothing was kept."
                : outcome === "skipped_backoff"
                  ? "Memory decision: skipped; the decision model failed recently and is paused."
                  : outcome === "skipped_queue"
                    ? "Memory decision: skipped; too many turns were waiting."
                    : outcome === "skipped_classification"
                    ? `Memory decision: skipped by data classification (${String(detail.reason ?? "not cleared")}); nothing was sent.`
                    : outcome === "skipped_unsupported_model"
                    ? `Memory decision: skipped; learning runs only on a decision model whose digest passed its measurement, and ${String(detail.statusText ?? "this one's hasn't")}, so nothing is asked.${typeof detail.fix === "string" ? ` Fix: ${detail.fix}.` : ""}`
                    : `Memory decision: ${outcome.replace("_", " ")}, so nothing was kept.`;
    // Which model's failure paused learning: the decision model's own (`failed`), else a writer's.
    const pauseWho = outcome === "failed" ? "The decision model failed" : (Array.isArray(detail.decisions) && (detail.decisions as KindRecord[]).some((r) => r.outcome === "writer_failed")) ? "A writer failed" : "A model failed";
    const paused = typeof detail.pausedForMs === "number" ? ` ${pauseWho}, so learning pauses for ${Math.round(detail.pausedForMs / 1000)} s.` : "";
    // Every decision that ran says plainly that its bands are not calibrated.
    const text = `${base}${paused} The decision model is not calibrated.`;
    try {
      this.#deps.appendEvent({
        sessionKey: turn.sessionKey,
        agentId: turn.agentId,
        runId: turn.runId,
        source: turn.source,
        text,
        metadata: { event: "memory_decision", outcome, calibration: DECISION_NOT_CALIBRATED, turnId: turn.assistantEntry.id, ...detail },
        ...(turn.paths ? { paths: turn.paths } : {}),
      });
    } catch (error) {
      console.warn(`[mindstone] the memory decision could not be recorded: ${error instanceof Error ? error.message : String(error)}`);
    }
  }

  /** The digest status last read for this model, with when (epoch ms), or undefined when none was read: to show only. */
  lastSupport(target: DecisionModelTarget | undefined): { status: MeasuredDigestStatus; at: number } | undefined {
    if (!target) return undefined;
    return this.#lastRead.get(`${target.baseUrl}|${target.model}`);
  }

  /** The digest status read now (shared with a read already in flight): for the learning status route. */
  support(target: DecisionModelTarget): Promise<MeasuredDigestStatus> {
    return this.#supportOf(target);
  }

  /** The decision model's digest status for learning, read now: before every decision, never from an earlier read. */
  async #supportOf(target: DecisionModelTarget): Promise<MeasuredDigestStatus> {
    const key = `${target.baseUrl}|${target.model}`;
    const inFlight = this.#reading.get(key);
    if (inFlight) return inFlight;
    const held: { read?: Promise<MeasuredDigestStatus> } = {};
    held.read = (async () => {
      // After this tick, so the read is in the map before it can end, and leaves it as it ends.
      await null;
      let status: MeasuredDigestStatus;
      try {
        status = await this.#deps.digestStatus({ baseUrl: target.baseUrl, model: target.model });
      } catch (error) {
        status = { state: "unreadable", reason: error instanceof Error ? error.message : String(error) };
      }
      this.#lastRead.set(key, { status, at: this.#now() });
      if (this.#reading.get(key) === held.read) this.#reading.delete(key);
      return status;
    })();
    this.#reading.set(key, held.read);
    return held.read;
  }

  async #learn(turn: LearningTurn, target: DecisionModelTarget, writerModel: string | undefined): Promise<void> {
    const decisionModel = target.name;
    if (this.#now() < this.#pausedUntil) {
      this.#record(turn, "skipped_backoff", { model: decisionModel, pausedUntil: new Date(this.#pausedUntil).toISOString() });
      return;
    }
    // The owner's own typed words only: quoted lines, an attached file's text and attachment notes are left out
    // (owner-words.ts). Nothing typed left, or a file block that can't be cut cleanly: nothing is asked.
    const ownerWords = ownerWordsForDecision(turn.userEntry.text ?? "");
    if (!ownerWords.ok) {
      this.#record(turn, "skipped_owner_words", { model: decisionModel, reason: ownerWords.reason });
      return;
    }
    const userText = ownerWords.text;
    const replyText = turn.assistantEntry.text ?? "";
    const recalled = [...new Set(turn.recalledMemoryIds)].slice(0, LEARNING_MAX_RECALLED_IDS);
    const learningTurn = { user: { id: turn.userEntry.id, text: userText }, reply: { id: turn.assistantEntry.id, text: replyText }, recalledMemoryIds: recalled };
    // Within the request limits (UTF-8 bytes): a shorter cut per message when needed.
    const state = memoryDecisionStateWithinLimits(learningTurn, target.model);
    if (!state) {
      this.#record(turn, "invalid", { model: decisionModel, purpose: "memory_decision", error: "the turn doesn't fit the decision request's limits even cut short" });
      return;
    }
    const started = this.#now();
    let run: DecideResult;
    try {
      // The usage ledger (#323): this runs in the turn's context (queued from it), so it counts against that turn.
      run = await withUsagePurpose("memory_decision", () => this.#deps.decide({
        target,
        definition: MEMORY_DECISION_DEFINITION,
        state,
        timeoutMs: this.#timeout(decisionModel, LEARNING_DECISION_TIMEOUT_MS),
        // Learning runs only on a decision model whose digest passed its measurement (the measured-digest table): once
        // the gate has validated the model (a refusal stays a refusal), any other digest, or one that can't be read, is
        // asked nothing. Fail closed.
        afterValidation: async () => {
          const support = await this.#supportOf(target);
          if (support.state !== "measured") throw new LearningUnsupportedModelError(support);
        },
      }));
    } catch (error) {
      if (error instanceof LearningUnsupportedModelError) {
        // Nothing was sent: recorded once per model, state and digest, never a failure that pauses learning.
        const support = error.status;
        const digest = support.state === "unsupported" ? support.digest : undefined;
        const recorded = `${target.baseUrl}|${target.model}|${support.state}|${digest ?? ""}`;
        if (this.#unsupportedRecorded !== recorded) {
          this.#unsupportedRecorded = recorded;
          const suggested = learningSuggestedModel();
          // The fix in doctor's words (learningUnsupportedFix): the measured model on this provider with its digest, or,
          // when this model already names the measured tag, the digest it has and the measured one (no setting to change).
          const fix = learningUnsupportedFix({ providerId: target.providerId, model: target.model }, support);
          this.#record(turn, "skipped_unsupported_model", {
            model: decisionModel,
            support: support.state,
            ...(digest ? { digest: digest.slice(0, 12) } : {}),
            ...(support.state === "unsupported" ? { measured: support.measured } : {}),
            ...(support.state === "unreadable" ? { reason: redactSecrets(support.reason).slice(0, 300) } : {}),
            statusText: redactSecrets(measuredDigestStatusText(support, "learning")).slice(0, 400),
            // The measured tag; the setting's value on this model's provider (a decision model is named provider/model) only
            // when it isn't the model already set.
            ...(suggested ? { suggested } : {}),
            ...(suggested && fix && !fix.sameTag ? { suggestedName: `${target.providerId}/${suggested}` } : {}),
            ...(fix ? { fix: fix.text } : {}),
          });
        }
        return;
      }
      this.#lastAnswered.delete(decisionModel);
      // Data classification refused the call (nothing sent): a skip, never a failure that pauses learning.
      if (isClassificationRefusal(error)) {
        this.#record(turn, "skipped_classification", { model: decisionModel, reason: error instanceof Error ? error.message : "refused" });
        return;
      }
      if (error instanceof DecisionError && (error.kind === "invalid_input" || error.kind === "too_large")) {
        // Refused locally, before anything was sent: asking again would fail the same way, so nothing is kept and
        // nothing pauses. A server's own 413 (server_too_large) is a failure like any other: recorded and paused.
        console.warn(`[mindstone] the memory decision request could not be sent (${decisionErrorText(error)}); nothing was kept from this turn`);
        this.#record(turn, "invalid", { model: decisionModel, purpose: "memory_decision", error: decisionErrorText(error) });
        return;
      }
      if (error instanceof DecisionModelRefusedError) {
        // Refused: no pause and no retry; the gate holds the refusal, and it is recorded once.
        const key = `${decisionModel}|${error.message}`;
        if (this.#refusalRecorded !== key) {
          this.#refusalRecorded = key;
          console.warn(`[mindstone] the background decision model ${decisionModel} is refused (${redactSecrets(error.message).slice(0, 300)}); learning stays off until it is fixed`);
          this.#record(turn, "refused", { model: decisionModel, purpose: "memory_decision", error: redactSecrets(error.message).slice(0, 300), ...(error.fix ? { fix: error.fix } : {}) });
        }
        return;
      }
      const message = decisionErrorText(error);
      const pause = this.#failed();
      console.warn(`[mindstone] the background decision model ${decisionModel} failed (${message}); decisions pause for ${Math.round(pause / 1000)} s`);
      this.#record(turn, "failed", { model: decisionModel, purpose: "memory_decision", durationMs: this.#now() - started, error: message, pausedForMs: pause });
      return;
    }
    this.#refusalRecorded = undefined;
    this.#unsupportedRecorded = undefined;
    this.#lastAnswered.set(decisionModel, this.#now());
    const decisionCall = {
      model: run.model,
      purpose: "memory_decision",
      durationMs: this.#now() - started,
      requests: run.requests,
      definition: run.definition,
      answers: decisionAnswersRecord(run),
      calibrated: false,
      calibration: DECISION_NOT_CALIBRATED,
    };
    const outcome = memoryDecisionFromRun(run, { ownerMessageId: turn.userEntry.id });
    if (outcome.outcome !== "kept") {
      this.#failures = 0;
      if (outcome.outcome === "none") this.#record(turn, "none", { ...decisionCall, decision: outcome.decision });
      else if (outcome.outcome === "uncertain") this.#record(turn, "uncertain", { ...decisionCall, uncertain: outcome.uncertain });
      // `kind` (the first kind dropped) is kept for one release beside `dropped`, for readers of the old record.
      else if (outcome.outcome === "conversation_only") this.#record(turn, "conversation_only", { ...decisionCall, dropped: outcome.dropped, kind: outcome.dropped[0] });
      else this.#record(turn, "not_owner", decisionCall);
      return;
    }
    // One memory per kind kept, each written by its own writer call, at most LEARNING_MAX_KINDS_PER_TURN a turn.
    const records: KindRecord[] = outcome.decisions.map((decision, i) => ({ ...decision, outcome: i < LEARNING_MAX_KINDS_PER_TURN ? "not_run" : "skipped_cap" }));
    const dropped = outcome.dropped;
    // The first kept kind's decision and id, kept for one release beside `decisions`, for readers of the old record.
    const recordOf = (top: Outcome, extra: Record<string, unknown> = {}) => {
      // Nothing kept: the record the outcome came from (a writer failure after an empty note is that failure's).
      const first = records.find((r) => r.outcome === "kept") ?? records.find((r) => r.outcome === top) ?? records[0]!;
      const { outcome: _o, learnedId, writer: firstWriter, ...decision } = first;
      this.#record(turn, top, { ...decisionCall, decisions: records, dropped, decision, ...(learnedId ? { learnedId } : {}), ...(firstWriter ? { writer: firstWriter } : {}), ...extra });
    };
    // The writer: the one set, else the model the turn actually ran on (the executor may have fallen back from
    // the configured one). Never the decision model: it answers typed questions only.
    const writer = writerModel ?? turn.chatModel;
    if (!writer) {
      this.#failures = 0;
      recordOf("no_writer");
      return;
    }
    let pausedForMs: number | undefined;
    for (const record of records) {
      if (record.outcome === "skipped_cap") continue;
      const kind = record.keep;
      const writerStarted = this.#now();
      let written: Awaited<ReturnType<BackgroundCall>>;
      try {
        written = await withUsagePurpose("memory_writer", () => this.#deps.call({
          config: turn.config,
          model: writer,
          system: memoryWriterSystemPrompt(kind),
          user: memoryWriterPrompt(learningTurn),
          maxTokens: LEARNING_WRITER_MAX_TOKENS,
          timeoutMs: this.#timeout(writer, LEARNING_WRITER_TIMEOUT_MS),
        }));
      } catch (error) {
        if (isClassificationRefusal(error)) {
          // Refused by data classification: a skip, never a failure; the kinds after it aren't written either.
          record.outcome = "skipped_classification";
          record.writer = { model: writer, reason: error instanceof Error ? error.message : "refused" };
          break;
        }
        const message = redactSecrets(error instanceof Error ? error.message : String(error)).slice(0, 300);
        // A failing writer pauses learning like a failing decision model: no call per turn into a model that can't answer.
        this.#lastAnswered.delete(writer);
        pausedForMs = this.#failed();
        console.warn(`[mindstone] the memory writer ${writer} failed (${message}); the kinds left from this turn are not written, and decisions pause for ${Math.round(pausedForMs / 1000)} s`);
        record.outcome = "writer_failed";
        record.writer = { model: writer, purpose: "memory_writer", durationMs: this.#now() - writerStarted, error: message };
        break;
      }
      this.#failures = 0;
      this.#lastAnswered.set(writer, this.#now());
      const writerCall = { model: written.model, purpose: "memory_writer", durationMs: this.#now() - writerStarted, usage: written.usage };
      record.writer = writerCall;
      const text = cleanLearnedMemoryText(written.text);
      if (!text) {
        record.outcome = "writer_empty";
        continue;
      }
      try {
        const { outcome: _o, learnedId: _l, writer: _w, ...decision } = record;
        const learned = writeLearnedMemory({
          config: turn.config,
          decision,
          text,
          sessionKey: turn.sessionKey,
          conversationId: memoryConversationLabel(turn.sessionKey),
          turnIds: [turn.userEntry.id, turn.assistantEntry.id],
          runId: turn.runId,
          agentId: turn.agentId,
          decisionModel: run.model,
          writerModel: written.model,
          ...(turn.paths ? { paths: turn.paths } : {}),
        });
        record.outcome = "kept";
        record.learnedId = learned.id;
      } catch (error) {
        const message = error instanceof Error ? error.message : String(error);
        console.warn(`[mindstone] the learned memory could not be written: ${message}`);
        record.outcome = "write_failed";
        record.writer = { ...writerCall, error: message.slice(0, 300) };
      }
    }
    if (records.some((r) => r.outcome === "kept")) this.#deps.indexWritten(turn.config, turn.paths);
    // Nothing kept: a writer failure (it pauses learning) is the turn's outcome whenever one happened, else the first
    // kind's own outcome. The old record's top-level fields come back for one release: the refusing writer and its
    // reason, and a failed write's error.
    const failedWriter = records.find((r) => r.outcome === "writer_failed");
    const top: Outcome = records.some((r) => r.outcome === "kept") ? "kept" : ((failedWriter ?? records.find((r) => r.outcome !== "not_run" && r.outcome !== "skipped_cap"))?.outcome as Outcome | undefined) ?? "writer_empty";
    const topRecord = records.find((r) => r.outcome === top);
    const legacy: Record<string, unknown> = top === "skipped_classification" ? { model: writer, reason: topRecord?.writer?.reason } : top === "write_failed" ? { error: topRecord?.writer?.error } : {};
    recordOf(top, { ...legacy, ...(pausedForMs === undefined ? {} : { pausedForMs }) });
  }
}

/**
 * The decision model and the writer, for doctor (`mindstone doctor` and the Console's GET /admin/doctor,
 * #317): whether the decision model is refused, whether it answers on /v1/systemone (core's probe: /api/show,
 * /api/tags, then one yes/no question; never /api/chat), that it is not calibrated, and a registry lookup of
 * the writer. With no decision model set, the suggestion of a tev1 tag the Ollama provider lists (/api/tags):
 * a suggestion only, nothing is turned on.
 */
export async function probeLearningDecisionModel(config: MindStoneConfig | undefined, options: { agentDir: string; timeoutMs: number; fetchImpl?: typeof fetch }): Promise<LearningProbe | undefined> {
  const settings = memoryLearningSettings(config);
  if (settings.refused) return { ok: false, refused: true, error: settings.refused.reason, fix: settings.refused.fix, calibrated: false };
  if (!settings.on) {
    if (settings.decisionModel || config?.memory?.learning?.enabled === false) return undefined;
    const ollama = firstOllamaProvider(readIsolatedModelsConfig(options.agentDir).config);
    const tags = await ollamaTagNames({ baseUrl: ollama?.baseUrl ?? ollamaBaseUrl(), timeoutMs: Math.min(options.timeoutMs, 3_000), ...(options.fetchImpl ? { fetchImpl: options.fetchImpl } : {}) });
    const tag = suggestedDecisionTag(tags);
    return tag ? { ok: false, suggestion: `${ollama?.providerId ?? "ollama"}/${tag}`, ...(ollama ? {} : { suggestionNeedsProvider: true }) } : undefined;
  }
  if (!settings.decision) return undefined;
  const pi = new PiMindStoneProvider({ agentDir: options.agentDir });
  const named = (model: string) => (model.indexOf("/") > 0 ? "isn't a registered model" : "isn't named as provider/model");
  let writer: LearningProbe["writer"];
  try {
    if (settings.writerModel) {
      writer = (await pi.hasModel(settings.writerModel))
        ? { ok: true, detail: `writer ${settings.writerModel}` }
        : { ok: false, detail: `writer ${settings.writerModel} ${named(settings.writerModel)}, so nothing can be kept until it is fixed or cleared` };
    } else {
      const chat = resolveAgentModelId({ config, agentId: config?.routing?.defaultAgentId ?? "default" });
      writer = (await pi.hasModel(chat))
        ? { ok: true, detail: `writer: the model that answers the turn (${chat})` }
        : { ok: true, detail: `writer: the model each turn actually runs on; the chat model setting ${chat} ${named(chat)}, so a turn runs on Pi's fallback and that model writes` };
    }
  } catch (error) {
    writer = { ok: false, detail: `the writer couldn't be checked: ${error instanceof Error ? error.message : String(error)}` };
  }
  // Whether learning runs on this model at all: its digest against the measured-digest table (the shared reader).
  const support = await learningDigestStatus({ baseUrl: settings.decision.baseUrl, model: settings.decision.model }, { timeoutMs: Math.min(options.timeoutMs, 3_000), ...(options.fetchImpl ? { fetchImpl: options.fetchImpl } : {}) });
  try {
    const probe = await probeDecisionModel({ baseUrl: settings.decision.baseUrl, model: settings.decision.model, timeoutMs: options.timeoutMs, ...(options.fetchImpl ? { fetchImpl: options.fetchImpl } : {}) });
    return probe.ok
      ? { ok: true, latencyMs: probe.latencyMs, writer, calibrated: false, support }
      : { ok: false, refused: probe.refused, error: probe.error, ...(probe.fix ? { fix: probe.fix } : {}), ...(probe.latencyMs !== undefined ? { latencyMs: probe.latencyMs } : {}), writer, calibrated: false, support };
  } catch (error) {
    return { ok: false, error: error instanceof Error ? error.message : String(error), writer, calibrated: false, support };
  }
}

export type LearningProbe = {
  ok: boolean;
  error?: string;
  latencyMs?: number;
  writer?: { ok: boolean; detail: string };
  /** The decision model will never answer as configured (a chat model, cloud or remote, not an Ollama provider...). */
  refused?: boolean;
  fix?: string;
  /** Always false until a calibration exists. */
  calibrated?: false;
  /** With no decision model set: the tev1 tag the Ollama provider lists, as provider/model. */
  suggestion?: string;
  suggestionNeedsProvider?: boolean;
  /** The decision model's digest against the measured-digest table: learning runs only when it is measured. */
  support?: MeasuredDigestStatus;
};

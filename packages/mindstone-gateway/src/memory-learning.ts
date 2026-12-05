/**
 * Learning from the owner's turns (#317 phase 2, PR 1): the queue that runs after a reply.
 *
 * - Which turns: the owner's own, unscoped, on the pi-session route, never a delegated child's
 *   (memoryLearningEligible). A Console user's, a connector stranger's, a tenant's or any scoped
 *   run's turn makes no decision call at all.
 * - When: after the reply, never ahead of it. Turns are queued one at a time on a later tick
 *   (as the recall index is), at most LEARNING_QUEUE_MAX waiting; a turn past that is skipped.
 * - The decision: one structured call to `routing.backgroundDecisionModel` (core's
 *   MEMORY_DECISION_SCHEMA), validated strictly in code whatever the provider promised. An invalid
 *   answer keeps nothing, and is logged.
 * - The writer: only when the decision keeps something; `routing.backgroundWriterModel`, else the
 *   model that answered the turn. Its text is masked and saved as a memory file with its provenance,
 *   indexed at once through the one indexing entry point.
 * - Failures: a call that fails (the model missing, an error, a timeout) is not retried; decisions
 *   pause for a while that doubles with each failure in a row (LEARNING_BACKOFF_*), and a turn in
 *   that pause makes no call. No loop: nothing here ever calls again on its own.
 * - The record: one `memory_decision` event in the turn's transcript, with the decision, the model
 *   ids, how long each call took, its usage and its purpose (no usage ledger exists yet). It never
 *   holds the models' prose.
 */
import type { MindStoneConfig, TranscriptEntry } from "@mindstone-agent/core";
import {
  MEMORY_DECISION_SCHEMA,
  MEMORY_DECISION_SYSTEM_PROMPT,
  LEARNING_MAX_RECALLED_IDS,
  memoryConversationLabel,
  memoryDecisionPrompt,
  memoryLearningSettings,
  memoryWriterPrompt,
  memoryWriterSystemPrompt,
  parseMemoryDecision,
  writeLearnedMemory,
  cleanLearnedMemoryText,
  redactSecrets,
  type LearnedMemoryKind,
  type MemoryDecision,
} from "@mindstone-agent/core";
import { PiMindStoneProvider } from "./pi-provider.js";

export const LEARNING_DECISION_TIMEOUT_MS = 20_000;
export const LEARNING_WRITER_TIMEOUT_MS = 30_000;
/** Room for a small reasoning model to think before its JSON. */
export const LEARNING_DECISION_MAX_TOKENS = 1024;
export const LEARNING_WRITER_MAX_TOKENS = 1024;
export const LEARNING_QUEUE_MAX = 16;
export const LEARNING_BACKOFF_BASE_MS = 30_000;
export const LEARNING_BACKOFF_MAX_MS = 30 * 60_000;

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
  sessionKey: string;
  agentId: string;
  runId: string;
  /** The owner's message this turn answered, and the reply as stored. */
  userEntry: TranscriptEntry;
  assistantEntry: TranscriptEntry;
  /** Ids of the memories recall put in this turn's prompt. */
  recalledMemoryIds: string[];
  /** The model that answered: the writer when no background writer is set. */
  chatModel: string;
  source?: TranscriptEntry["source"];
};

export type LearningDeps = {
  call: BackgroundCall;
  /** Appends an event to the turn's transcript. */
  appendEvent: (input: { sessionKey: string; agentId: string; runId: string; source?: TranscriptEntry["source"]; text: string; metadata: Record<string, unknown> }) => void;
  /** Indexes memory files just written (the one indexing entry point). */
  indexWritten: (config: MindStoneConfig | undefined) => void;
  now?: () => number;
};

/**
 * Whether a turn may be learned from: the owner's own (audience owner), unscoped, on the pi-session
 * route, not a delegated child's (its message is the asking agent's, not the owner's words).
 */
export function memoryLearningEligible(input: { mode: string; audience: string; scope?: Record<string, string>; delegateChild: boolean }): boolean {
  return input.mode === "pi-session" && input.audience === "owner" && !input.scope && !input.delegateChild;
}

type Outcome = "kept" | "none" | "invalid" | "failed" | "writer_failed" | "writer_empty" | "write_failed" | "skipped_backoff" | "skipped_queue";

export class MemoryLearningQueue {
  readonly #deps: LearningDeps;
  #tail: Promise<void> = Promise.resolve();
  #waiting = 0;
  #failures = 0;
  #pausedUntil = 0;

  constructor(deps: LearningDeps) {
    this.#deps = deps;
  }

  #now(): number {
    return this.#deps.now?.() ?? Date.now();
  }

  /** Never throws and never waits: the turn's reply goes out whatever happens here. */
  enqueue(turn: LearningTurn): void {
    const settings = memoryLearningSettings(turn.config);
    if (!settings.on || !settings.decisionModel) return;
    if (this.#waiting >= LEARNING_QUEUE_MAX) {
      this.#record(turn, "skipped_queue", { model: settings.decisionModel, error: `${LEARNING_QUEUE_MAX} turns already wait for a decision` });
      return;
    }
    this.#waiting += 1;
    this.#tail = this.#tail
      .then(async () => {
        await new Promise<void>((resolve) => setImmediate(resolve));
        await this.#learn(turn, settings.decisionModel!, settings.writerModel);
      })
      .catch((error: unknown) => {
        console.warn(`[mindstone] learning from a turn failed: ${error instanceof Error ? error.message : String(error)}`);
      })
      .finally(() => {
        this.#waiting -= 1;
      });
  }

  /** Resolves when every queued turn is done (tests and shutdown). */
  idle(): Promise<void> {
    return this.#tail;
  }

  #record(turn: LearningTurn, outcome: Outcome, detail: Record<string, unknown>): void {
    const decision = detail.decision as MemoryDecision | undefined;
    const text = outcome === "kept" && decision
      ? `Memory decision: kept a ${decision.keep} (importance ${decision.importance.toFixed(2)}).`
      : outcome === "none"
        ? "Memory decision: nothing to keep."
        : outcome === "invalid"
          ? "Memory decision: the decision model's answer was invalid, so nothing was kept."
          : outcome === "skipped_backoff"
            ? "Memory decision: skipped; the decision model failed recently and is paused."
            : outcome === "skipped_queue"
              ? "Memory decision: skipped; too many turns were waiting."
              : `Memory decision: ${outcome.replace("_", " ")}, so nothing was kept.`;
    try {
      this.#deps.appendEvent({
        sessionKey: turn.sessionKey,
        agentId: turn.agentId,
        runId: turn.runId,
        source: turn.source,
        text,
        metadata: { event: "memory_decision", outcome, turnId: turn.assistantEntry.id, ...detail },
      });
    } catch (error) {
      console.warn(`[mindstone] the memory decision could not be recorded: ${error instanceof Error ? error.message : String(error)}`);
    }
  }

  async #learn(turn: LearningTurn, decisionModel: string, writerModel: string | undefined): Promise<void> {
    if (this.#now() < this.#pausedUntil) {
      this.#record(turn, "skipped_backoff", { model: decisionModel, pausedUntil: new Date(this.#pausedUntil).toISOString() });
      return;
    }
    const userText = turn.userEntry.text ?? "";
    const replyText = turn.assistantEntry.text ?? "";
    const recalled = [...new Set(turn.recalledMemoryIds)].slice(0, LEARNING_MAX_RECALLED_IDS);
    const learningTurn = { user: { id: turn.userEntry.id, text: userText }, reply: { id: turn.assistantEntry.id, text: replyText }, recalledMemoryIds: recalled };
    const started = this.#now();
    let answer: Awaited<ReturnType<BackgroundCall>>;
    try {
      answer = await this.#deps.call({
        config: turn.config,
        model: decisionModel,
        system: MEMORY_DECISION_SYSTEM_PROMPT,
        user: memoryDecisionPrompt(learningTurn),
        maxTokens: LEARNING_DECISION_MAX_TOKENS,
        timeoutMs: LEARNING_DECISION_TIMEOUT_MS,
        jsonSchema: { name: "memory_decision", schema: MEMORY_DECISION_SCHEMA as unknown as Record<string, unknown> },
      });
    } catch (error) {
      this.#failures += 1;
      const pause = Math.min(LEARNING_BACKOFF_MAX_MS, LEARNING_BACKOFF_BASE_MS * 2 ** (this.#failures - 1));
      this.#pausedUntil = this.#now() + pause;
      const message = redactSecrets(error instanceof Error ? error.message : String(error)).slice(0, 300);
      console.warn(`[mindstone] the background decision model ${decisionModel} failed (${message}); decisions pause for ${Math.round(pause / 1000)} s`);
      this.#record(turn, "failed", { model: decisionModel, purpose: "memory_decision", durationMs: this.#now() - started, error: message, pausedForMs: pause });
      return;
    }
    this.#failures = 0;
    const decisionCall = { model: answer.model, purpose: "memory_decision", durationMs: this.#now() - started, usage: answer.usage, structured: answer.structured };
    const parsed = parseMemoryDecision(answer.text, { messageIds: [turn.userEntry.id, turn.assistantEntry.id], memoryIds: recalled });
    if (!parsed.ok) {
      console.warn(`[mindstone] the background decision model's answer was invalid (${parsed.error}); nothing was kept from this turn`);
      this.#record(turn, "invalid", { ...decisionCall, error: parsed.error });
      return;
    }
    const decision = parsed.decision;
    if (decision.keep === "none") {
      this.#record(turn, "none", { ...decisionCall, decision });
      return;
    }
    const kind = decision.keep as LearnedMemoryKind;
    const writer = writerModel ?? turn.chatModel;
    const writerStarted = this.#now();
    let written: Awaited<ReturnType<BackgroundCall>>;
    try {
      written = await this.#deps.call({
        config: turn.config,
        model: writer,
        system: memoryWriterSystemPrompt(kind),
        user: memoryWriterPrompt(learningTurn),
        maxTokens: LEARNING_WRITER_MAX_TOKENS,
        timeoutMs: LEARNING_WRITER_TIMEOUT_MS,
      });
    } catch (error) {
      const message = redactSecrets(error instanceof Error ? error.message : String(error)).slice(0, 300);
      console.warn(`[mindstone] the memory writer ${writer} failed (${message}); nothing was kept from this turn`);
      this.#record(turn, "writer_failed", { ...decisionCall, decision, writer: { model: writer, purpose: "memory_writer", durationMs: this.#now() - writerStarted, error: message } });
      return;
    }
    const writerCall = { model: written.model, purpose: "memory_writer", durationMs: this.#now() - writerStarted, usage: written.usage };
    const text = cleanLearnedMemoryText(written.text);
    if (!text) {
      this.#record(turn, "writer_empty", { ...decisionCall, decision, writer: writerCall });
      return;
    }
    let learned: { id: string; file: string };
    try {
      learned = writeLearnedMemory({
        config: turn.config,
        decision: { ...decision, keep: kind },
        text,
        sessionKey: turn.sessionKey,
        conversationId: memoryConversationLabel(turn.sessionKey),
        turnIds: [turn.userEntry.id, turn.assistantEntry.id],
        runId: turn.runId,
        agentId: turn.agentId,
        decisionModel: answer.model,
        writerModel: written.model,
      });
    } catch (error) {
      const message = error instanceof Error ? error.message : String(error);
      console.warn(`[mindstone] the learned memory could not be written: ${message}`);
      this.#record(turn, "write_failed", { ...decisionCall, decision, writer: writerCall, error: message.slice(0, 300) });
      return;
    }
    this.#deps.indexWritten(turn.config);
    this.#record(turn, "kept", { ...decisionCall, decision, writer: writerCall, learnedId: learned.id });
  }
}

/**
 * Whether the background decision model answers, for doctor (`mindstone doctor` and the Console's
 * GET /admin/doctor): the Console's provider Test, against exactly that model. Undefined when learning
 * is off, so nothing is called.
 */
export async function probeLearningDecisionModel(config: MindStoneConfig | undefined, options: { agentDir: string; timeoutMs: number }): Promise<{ ok: boolean; error?: string; latencyMs?: number } | undefined> {
  const settings = memoryLearningSettings(config);
  if (!settings.on || !settings.decisionModel) return undefined;
  const slash = settings.decisionModel.indexOf("/");
  if (slash <= 0) return { ok: false, error: "it isn't named as provider/model" };
  try {
    const result = await new PiMindStoneProvider({ agentDir: options.agentDir }).testModel(settings.decisionModel.slice(0, slash), settings.decisionModel.slice(slash + 1), options.timeoutMs);
    return result.ok ? { ok: true, latencyMs: result.latencyMs } : { ok: false, error: result.error, ...(result.latencyMs !== undefined ? { latencyMs: result.latencyMs } : {}) };
  } catch (error) {
    return { ok: false, error: error instanceof Error ? error.message : String(error) };
  }
}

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
 *   ids, how long each call took, its usage and its purpose (and the usage ledger, #323, counts each call). It never
 *   holds the models' prose.
 */
import type { MindStoneConfig, TranscriptEntry } from "@mindstone-agent/core";
import {
  MEMORY_DECISION_SCHEMA,
  MEMORY_DECISION_SYSTEM_PROMPT,
  LEARNING_MAX_RECALLED_IDS,
  memoryConversationLabel,
  resolveAgentModelId,
  memoryDecisionPrompt,
  memoryLearningSettings,
  memoryWriterPrompt,
  memoryWriterSystemPrompt,
  parseMemoryDecision,
  writeLearnedMemory,
  cleanLearnedMemoryText,
  redactSecrets,
  withUsagePurpose,
  type LearnedMemoryKind,
  type MemoryDecision,
} from "@mindstone-agent/core";
import { PiMindStoneProvider } from "./pi-provider.js";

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
  /** The model the turn actually ran on (the route result's), when known: the writer when no background writer is set. */
  chatModel?: string;
  source?: TranscriptEntry["source"];
};

export type LearningDeps = {
  call: BackgroundCall;
  /** Appends an event to the turn's transcript. */
  appendEvent: (input: { sessionKey: string; agentId: string; runId: string; source?: TranscriptEntry["source"]; text: string; metadata: Record<string, unknown> }) => void;
  /** Indexes memory files just written (the one indexing entry point). */
  indexWritten: (config: MindStoneConfig | undefined) => void;
  /** The config as it is when the decision runs (the gateway's loader); absent: the turn's. */
  liveConfig?: () => MindStoneConfig | undefined;
  now?: () => number;
};

/**
 * Whether a turn may be learned from: the owner's own (audience owner), unscoped, on the pi-session
 * route, not a delegated child's (its message is the asking agent's, not the owner's words).
 */
export function memoryLearningEligible(input: { mode: string; audience: string; scope?: Record<string, string>; delegateChild: boolean }): boolean {
  return input.mode === "pi-session" && input.audience === "owner" && !input.scope && !input.delegateChild;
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

type Outcome = "kept" | "none" | "invalid" | "failed" | "writer_failed" | "writer_empty" | "write_failed" | "skipped_backoff" | "skipped_queue";

export class MemoryLearningQueue {
  readonly #deps: LearningDeps;
  #tail: Promise<void> = Promise.resolve();
  #waiting = 0;
  #failures = 0;
  #pausedUntil = 0;
  /** When each model last answered: a model not heard from recently gets the cold timeout. */
  readonly #lastAnswered = new Map<string, number>();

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
    if (!settings.on || !settings.decisionModel) return;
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
        if (!live.on || !live.decisionModel) return;
        await this.#learn({ ...turn, config }, live.decisionModel, live.writerModel);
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
      // The usage ledger (#323): this runs in the turn's context (queued from it), so it counts against that turn.
      answer = await withUsagePurpose("memory_decision", () => this.#deps.call({
        config: turn.config,
        model: decisionModel,
        system: MEMORY_DECISION_SYSTEM_PROMPT,
        user: memoryDecisionPrompt(learningTurn),
        maxTokens: LEARNING_DECISION_MAX_TOKENS,
        timeoutMs: this.#timeout(decisionModel, LEARNING_DECISION_TIMEOUT_MS),
        jsonSchema: { name: "memory_decision", schema: MEMORY_DECISION_SCHEMA as unknown as Record<string, unknown> },
      }));
    } catch (error) {
      const message = redactSecrets(error instanceof Error ? error.message : String(error)).slice(0, 300);
      this.#lastAnswered.delete(decisionModel);
      const pause = this.#failed();
      console.warn(`[mindstone] the background decision model ${decisionModel} failed (${message}); decisions pause for ${Math.round(pause / 1000)} s`);
      this.#record(turn, "failed", { model: decisionModel, purpose: "memory_decision", durationMs: this.#now() - started, error: message, pausedForMs: pause });
      return;
    }
    this.#lastAnswered.set(decisionModel, this.#now());
    const decisionCall = { model: answer.model, purpose: "memory_decision", durationMs: this.#now() - started, usage: answer.usage, structured: answer.structured };
    const parsed = parseMemoryDecision(answer.text, { messageIds: [turn.userEntry.id, turn.assistantEntry.id], memoryIds: recalled, ownerMessageId: turn.userEntry.id });
    if (!parsed.ok) {
      console.warn(`[mindstone] the background decision model's answer was invalid (${parsed.error}); nothing was kept from this turn`);
      this.#record(turn, "invalid", { ...decisionCall, error: parsed.error });
      return;
    }
    const decision = parsed.decision;
    if (parsed.repairs.length) {
      // Names and counts only, never the answer's text.
      console.warn(`[mindstone] the background decision model's answer was repaired (${parsed.repairs.join("; ")}); the rest of the decision stands`);
      Object.assign(decisionCall, { repairs: parsed.repairs });
    }
    if (decision.keep === "none") {
      this.#failures = 0;
      this.#record(turn, "none", { ...decisionCall, decision });
      return;
    }
    const kind = decision.keep as LearnedMemoryKind;
    // The writer: the one set, else the model the turn actually ran on (the executor may have fallen
    // back from the configured one), else the decision model, which is known to answer.
    const writer = writerModel ?? turn.chatModel ?? decisionModel;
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
      const message = redactSecrets(error instanceof Error ? error.message : String(error)).slice(0, 300);
      // A failing writer pauses learning like a failing decision model: no call per turn into a model that can't answer.
      this.#lastAnswered.delete(writer);
      const pause = this.#failed();
      console.warn(`[mindstone] the memory writer ${writer} failed (${message}); nothing was kept from this turn, and decisions pause for ${Math.round(pause / 1000)} s`);
      this.#record(turn, "writer_failed", { ...decisionCall, decision, writer: { model: writer, purpose: "memory_writer", durationMs: this.#now() - writerStarted, error: message }, pausedForMs: pause });
      return;
    }
    this.#failures = 0;
    this.#lastAnswered.set(writer, this.#now());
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
 * Whether the background decision model answers, and who writes, for doctor (`mindstone doctor` and
 * the Console's GET /admin/doctor): the Console's provider Test against exactly the decision model,
 * and a registry lookup of the writer (#317 review). Undefined when learning is off: nothing is called.
 */
export async function probeLearningDecisionModel(config: MindStoneConfig | undefined, options: { agentDir: string; timeoutMs: number }): Promise<LearningProbe | undefined> {
  const settings = memoryLearningSettings(config);
  if (!settings.on || !settings.decisionModel) return undefined;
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
        : { ok: true, detail: `writer: the model each turn actually runs on; the chat model setting ${chat} ${named(chat)}, so a turn runs on Pi's fallback and that model writes (the decision model when it isn't known)` };
    }
  } catch (error) {
    writer = { ok: false, detail: `the writer couldn't be checked: ${error instanceof Error ? error.message : String(error)}` };
  }
  const slash = settings.decisionModel.indexOf("/");
  if (slash <= 0) return { ok: false, error: "it isn't named as provider/model", writer };
  try {
    const result = await pi.testModel(settings.decisionModel.slice(0, slash), settings.decisionModel.slice(slash + 1), options.timeoutMs);
    return result.ok ? { ok: true, latencyMs: result.latencyMs, writer } : { ok: false, error: result.error, ...(result.latencyMs !== undefined ? { latencyMs: result.latencyMs } : {}), writer };
  } catch (error) {
    return { ok: false, error: error instanceof Error ? error.message : String(error), writer };
  }
}

export type LearningProbe = { ok: boolean; error?: string; latencyMs?: number; writer?: { ok: boolean; detail: string } };

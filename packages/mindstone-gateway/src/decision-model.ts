/**
 * The gateway's decision model (#317 phase 2, decision models): one gate both background decisions (learning
 * and the working note) go through.
 *
 * - Before a model's first decision, and again after any failure, it is validated: refused in every mode when
 *   it is cloud or remote, a chat model, or on a server without /v1/systemone (core's probeDecisionModel); a
 *   refusal is kept for DECISION_REFUSAL_HOLD_MS, so a refused model is not asked again turn after turn.
 * - Each decision is a Definition run over /v1/systemone (core's runDecision). Every HTTP request is counted
 *   in the usage ledger under the caller's purpose (memory_decision, working_note_decision) with its latency
 *   and model; the protocol reports no tokens, so none are recorded (never an estimate).
 * - Nothing here chats: the writer stays on the chat path (PiMindStoneProvider.completeExact).
 */
import {
  DecisionError,
  probeDecisionModel,
  recordModelUsage,
  runDecision,
  withUsagePurpose,
  DECISION_PROBE_TIMEOUT_MS,
  type DecisionDefinition,
  type DecisionModelTarget,
  type DecisionProbe,
  type DecisionRun,
  type SystemOneAttempt,
} from "@mindstone-agent/core";

export const DECISION_REFUSAL_HOLD_MS = 30 * 60_000;

/** A decision model that will not answer as configured: learning and the working note stay off. */
export class DecisionModelRefusedError extends Error {
  readonly fix: string | undefined;
  constructor(message: string, fix?: string) {
    super(message);
    this.name = "DecisionModelRefusedError";
    this.fix = fix;
  }
}

export type DecideInput = {
  target: DecisionModelTarget;
  definition: DecisionDefinition;
  state: Record<string, unknown>;
  timeoutMs: number;
};

export type DecideResult = DecisionRun & { model: string };

/** What the queues call for a decision. Throws DecisionModelRefusedError, DecisionError or another error. */
export type DecisionCall = (input: DecideInput) => Promise<DecideResult>;

type GateOptions = { fetchImpl?: typeof fetch; now?: () => number; probeTimeoutMs?: number };

export class DecisionModelGate {
  readonly #options: GateOptions;
  readonly #validated = new Set<string>();
  readonly #refused = new Map<string, { until: number; reason: string; fix?: string }>();

  constructor(options: GateOptions = {}) {
    this.#options = options;
  }

  #now(): number {
    return this.#options.now?.() ?? Date.now();
  }

  #key(target: DecisionModelTarget): string {
    return `${target.baseUrl}|${target.model}`;
  }

  /** The refusal in force for this model, if any (sync: the turn path and the admin routes read it). */
  refusal(target: DecisionModelTarget | undefined): { reason: string; fix?: string } | undefined {
    if (!target) return undefined;
    const held = this.#refused.get(this.#key(target));
    if (!held) return undefined;
    if (this.#now() >= held.until) {
      this.#refused.delete(this.#key(target));
      return undefined;
    }
    return { reason: held.reason, ...(held.fix ? { fix: held.fix } : {}) };
  }

  /** The model must be validated again before its next decision (after any failure). */
  invalidate(target: DecisionModelTarget): void {
    this.#validated.delete(this.#key(target));
  }

  /** Records the probe's own request in the ledger as a provider test. */
  #recordAttempt(target: DecisionModelTarget, attempt: SystemOneAttempt): void {
    recordModelUsage({ provider: target.providerId, model: target.model, durationMs: attempt.durationMs, stopReason: attempt.ok ? "stop" : "error" }, "memory_decision");
  }

  async #validate(target: DecisionModelTarget): Promise<void> {
    const key = this.#key(target);
    if (this.#validated.has(key)) return;
    const held = this.refusal(target);
    if (held) throw new DecisionModelRefusedError(held.reason, held.fix);
    const probe: DecisionProbe = await withUsagePurpose("provider_test", () => probeDecisionModel({
      baseUrl: target.baseUrl,
      model: target.model,
      timeoutMs: this.#options.probeTimeoutMs ?? DECISION_PROBE_TIMEOUT_MS,
      ...(this.#options.fetchImpl ? { fetchImpl: this.#options.fetchImpl } : {}),
      ...(this.#options.now ? { now: this.#options.now } : {}),
      onAttempt: (attempt) => this.#recordAttempt(target, attempt),
    }));
    if (probe.ok) {
      this.#validated.add(key);
      return;
    }
    if (probe.refused) {
      this.#refused.set(key, { until: this.#now() + DECISION_REFUSAL_HOLD_MS, reason: probe.error, ...(probe.fix ? { fix: probe.fix } : {}) });
      throw new DecisionModelRefusedError(probe.error, probe.fix);
    }
    throw new Error(`the decision model ${target.name} did not answer the probe: ${probe.error}`);
  }

  /** Validates the model (once, until a failure), then runs the Definition. Usage is counted per request under the caller's purpose. */
  decide: DecisionCall = async (input) => {
    await this.#validate(input.target);
    try {
      const run = await runDecision({
        definition: input.definition,
        state: input.state,
        model: input.target.model,
        baseUrl: input.target.baseUrl,
        timeoutMs: input.timeoutMs,
        ...(this.#options.fetchImpl ? { fetchImpl: this.#options.fetchImpl } : {}),
        ...(this.#options.now ? { now: this.#options.now } : {}),
        onAttempt: (attempt) => this.#recordAttempt(input.target, attempt),
      });
      return { ...run, model: input.target.name };
    } catch (error) {
      this.invalidate(input.target);
      if (error instanceof DecisionError && error.kind === "no_systemone") {
        // The server has no /v1/systemone: held as refused, like the probe's verdict.
        this.#refused.set(this.#key(input.target), { until: this.#now() + DECISION_REFUSAL_HOLD_MS, reason: error.message, fix: "upgrade the Ollama host to 0.35.0 or later, then pull a decision model" });
      }
      throw error;
    }
  };
}

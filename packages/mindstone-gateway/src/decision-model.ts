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
import { checkClassifiedModelCall } from "@mindstone-agent/core";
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

/** A decision model that will not answer as configured: learning and the working note's background updates stay off. */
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
  /** How long the run may take, from when it starts (after validation). */
  timeoutMs?: number;
  /**
   * An absolute cut-off (ms since the epoch) in place of timeoutMs, for a caller on the reply path (the recall
   * check): a request still running is cut off at it, and a failure caused by it (the caller's own budget) does not
   * make the model validate again. With it set, a model not validated is never probed here: the probe starts in
   * the background (warm) and the call fails with DecisionModelNotValidatedError, which counts against nothing.
   */
  deadline?: number;
  /** With `deadline`: epoch ms after which no request (or retry) starts, the caller's budget. Defaults to `deadline`. */
  startBy?: number;
  /** Called just before each HTTP request is sent (a caller counting what was really sent). */
  onSend?: () => void;
  /**
   * Called once the model is validated and before any request of the run is sent (learning's measured-digest check): a
   * throw sends nothing, holds nothing against the model, and reaches the caller as it was thrown.
   */
  afterValidation?: () => Promise<void>;
};

export type DecideResult = DecisionRun & { model: string };

/** A reply-path call found the model not validated: its probe was started in the background; nothing was sent. */
export class DecisionModelNotValidatedError extends Error {
  constructor(name: string) {
    super(`the decision model ${name} is not validated yet; its probe runs in the background`);
    this.name = "DecisionModelNotValidatedError";
  }
}

/** What the queues call for a decision. Throws DecisionModelRefusedError, DecisionError or another error. */
export type DecisionCall = (input: DecideInput) => Promise<DecideResult>;

type GateOptions = { fetchImpl?: typeof fetch; now?: () => number; probeTimeoutMs?: number };

export class DecisionModelGate {
  readonly #options: GateOptions;
  readonly #validated = new Set<string>();
  /** A validation in flight, per model: concurrent first decisions share one probe. */
  readonly #validating = new Map<string, Promise<void>>();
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

  /** Whether this model passed the gate's probe and has not failed since. */
  validated(target: DecisionModelTarget | undefined): boolean {
    return Boolean(target && this.#validated.has(this.#key(target)));
  }

  /**
   * Records one /v1/systemone request in the usage ledger. The purpose in context wins (the caller's
   * memory_decision or working_note_decision; provider_test around the gate's probe); `fallback` is used only
   * when none is set. Only the gate's requests are ledgered: doctor's probe is not.
   */
  #recordAttempt(target: DecisionModelTarget, attempt: SystemOneAttempt, fallback: "provider_test" | "memory_decision"): void {
    recordModelUsage({ provider: target.providerId, model: target.model, durationMs: attempt.durationMs, stopReason: attempt.ok ? "stop" : "error" }, fallback);
  }

  async #validate(target: DecisionModelTarget): Promise<void> {
    const key = this.#key(target);
    if (this.#validated.has(key)) return;
    const held = this.refusal(target);
    if (held) throw new DecisionModelRefusedError(held.reason, held.fix);
    const inFlight = this.#validating.get(key);
    if (inFlight) return inFlight;
    const validation = this.#probe(target, key).finally(() => this.#validating.delete(key));
    this.#validating.set(key, validation);
    return validation;
  }

  async #probe(target: DecisionModelTarget, key: string): Promise<void> {
    const probe: DecisionProbe = await withUsagePurpose("provider_test", () => probeDecisionModel({
      baseUrl: target.baseUrl,
      model: target.model,
      timeoutMs: this.#options.probeTimeoutMs ?? DECISION_PROBE_TIMEOUT_MS,
      ...(this.#options.fetchImpl ? { fetchImpl: this.#options.fetchImpl } : {}),
      ...(this.#options.now ? { now: this.#options.now } : {}),
      onAttempt: (attempt) => this.#recordAttempt(target, attempt, "provider_test"),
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

  /**
   * Starts the model's validation (the probe, shared with any already in flight) without waiting for it: the
   * recall check (#317 PR C) runs on the reply path and can't wait up to 120 s for a cold probe, so a turn that
   * finds the model not yet validated asks nothing, and a later turn finds it validated. Never throws.
   */
  warm(target: DecisionModelTarget): void {
    this.#validate(target).catch(() => undefined);
  }

  /** Validates the model (once, until a failure), then runs the Definition. Usage is counted per request under the caller's purpose. */
  decide: DecisionCall = async (input) => {
    // Data classification (#324 PR 3): the decision model reads the owner's messages, so it is checked
    // like any model call against the scope the job runs in (the probe below sends fixed text only).
    checkClassifiedModelCall(input.target.name);
    if (input.deadline !== undefined) {
      // On the reply path: never wait for a probe (up to 120 s cold). A held refusal is still a refusal.
      const held = this.refusal(input.target);
      if (held) throw new DecisionModelRefusedError(held.reason, held.fix);
      if (!this.validated(input.target)) {
        this.warm(input.target);
        throw new DecisionModelNotValidatedError(input.target.name);
      }
    } else {
      await this.#validate(input.target);
    }
    if (input.afterValidation) await input.afterValidation();
    const startBy = input.startBy ?? input.deadline;
    if (startBy !== undefined && this.#now() >= startBy) {
      // The caller's budget ended: nothing is sent, and nothing is held against the model.
      throw new DecisionError("backend_error", "the caller's start-by time passed before the request could start");
    }
    const timeoutMs = input.deadline !== undefined ? input.deadline - this.#now() : input.timeoutMs ?? DECISION_PROBE_TIMEOUT_MS;
    try {
      const run = await runDecision({
        definition: input.definition,
        state: input.state,
        model: input.target.model,
        baseUrl: input.target.baseUrl,
        timeoutMs,
        ...(startBy !== undefined ? { startBy } : {}),
        ...(input.onSend ? { onSend: input.onSend } : {}),
        ...(this.#options.fetchImpl ? { fetchImpl: this.#options.fetchImpl } : {}),
        ...(this.#options.now ? { now: this.#options.now } : {}),
        onAttempt: (attempt) => this.#recordAttempt(input.target, attempt, "memory_decision"),
      });
      return { ...run, model: input.target.name };
    } catch (error) {
      // A request the caller's own budget stopped (cut off at the deadline, or not started after start-by) says nothing
      // about the model: it stays validated. Any other failure (a server error, a malformed answer) does.
      const callerStopped = input.deadline !== undefined && (this.#now() >= input.deadline || (startBy !== undefined && this.#now() >= startBy && error instanceof DecisionError && /start-by/.test(error.message)));
      if (callerStopped && !(error instanceof DecisionError && error.kind === "no_systemone")) throw error;
      this.invalidate(input.target);
      if (error instanceof DecisionError && error.kind === "no_systemone") {
        // The server has no /v1/systemone: held as refused, like the probe's verdict.
        this.#refused.set(this.#key(input.target), { until: this.#now() + DECISION_REFUSAL_HOLD_MS, reason: error.message, fix: "upgrade the Ollama host to 0.35.0 or later, then pull a decision model" });
      }
      throw error;
    }
  };
}

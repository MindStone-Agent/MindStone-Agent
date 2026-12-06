import { AsyncLocalStorage } from "node:async_hooks";
import type { ClassificationPolicy } from "./config.js";
import { detectClassified, detectedLevel, policyDetectorOptions } from "./detectors.js";
import type { LoadedClassificationPolicy } from "./ledger.js";
import { levelName, levelRank, maxLevel } from "./levels.js";
import { decide, isPolicyTicket, verifyPolicyTicket } from "./policy.js";
import type { PolicyTicket } from "./types.js";

/**
 * The ticketed entry points (#324 PR 3, DATA_CLASSIFICATION_DESIGN.md §3.1): every model call the Pi
 * runtime makes is checked against the classification scope it runs in.
 *
 * A turn, or a background job (a title, a summary, a learning decision, a compaction), runs inside a
 * scope that carries the policy, the ticket preflight minted, and the content's level (live: it reads
 * the conversation's level again on each call). The guarded runtime (gateway `guardModelRuntime`)
 * calls `checkClassifiedModelCall` before each `completeSimple` and `streamSimple` with the model it
 * was actually handed, so a call the gateway never wrote (Pi's compaction, a fallback model, cache
 * warming) is checked too. With classification off nothing is checked and nothing changes.
 */
export type ClassificationCallScope = {
  readonly loaded: LoadedClassificationPolicy;
  /** The ticket preflight minted for this turn; background jobs decide per call and carry none. */
  readonly ticket?: PolicyTicket;
  /** The level of what this scope's calls carry: read on every call. */
  readonly level: () => string;
  readonly reasons?: readonly string[];
  /** #323's purpose name: chat_reply, title, summary, memory_decision, compaction, vision_describe… */
  readonly purpose: string;
  readonly sessionKey?: string;
  /** A probe of fixed text (the provider Test, an embedder health check): exempt, with a reason. */
  readonly exempt?: string;
  /** Set when the scope's turn ended: a call made after that (a cache-warming timer) has no ticket. */
  closed?: boolean;
  /** The last call this scope refused, for the caller to tell the user why its turn ended. */
  refused?: ClassificationCallRefusal;
};

export type ClassificationCallRefusal = {
  model: string;
  level: string;
  reasons: string[];
  why: "no_scope" | "closed" | "forged_ticket" | "uncleared" | "payload";
};

/**
 * What a refused call's error says inside Pi (a refused stream's message, a stopped request): a fixed
 * phrase with no digits, so Pi's retry rule (which matches status codes anywhere) never retries it,
 * and the gateway can tell a refusal from any other failure.
 */
export const CLASSIFICATION_REFUSAL_MARKER = "data classification stopped this model call; nothing was sent";

/** True for an error a classification refusal caused: the refusal itself, or Pi's failure carrying the marker. */
export function isClassificationRefusal(error: unknown): boolean {
  if (error instanceof ClassificationCallRefusedError) return true;
  const message = error instanceof Error ? error.message : typeof error === "string" ? error : "";
  return message.includes(CLASSIFICATION_REFUSAL_MARKER);
}

/** A model call classification refused: nothing was sent. */
export class ClassificationCallRefusedError extends Error {
  readonly refusal: ClassificationCallRefusal;
  constructor(refusal: ClassificationCallRefusal, policy?: ClassificationPolicy) {
    const name = policy ? levelName(policy.order, refusal.level) : refusal.level;
    super(
      refusal.why === "no_scope" || refusal.why === "closed"
        ? `a model call to ${refusal.model} was refused: it isn't part of a classified turn`
        : refusal.why === "forged_ticket"
          ? `a model call to ${refusal.model} was refused: its classification ticket isn't one the gateway issued`
          : `a model call to ${refusal.model} was refused: it isn't cleared for ${name} data`,
    );
    this.name = "ClassificationCallRefusedError";
    this.refusal = refusal;
  }
}

const storage = new AsyncLocalStorage<ClassificationCallScope>();

/** Runs `fn` with model calls under it checked against `scope`. */
export function withClassificationScope<T>(scope: ClassificationCallScope, fn: () => T): T {
  return storage.run(scope, fn);
}

/** Runs `fn` as a probe of fixed text (exempt from checks: it carries no user data). */
export function withClassificationExempt<T>(reason: string, loaded: LoadedClassificationPolicy, fn: () => T): T {
  return storage.run({ loaded, level: () => loaded.policy.order.bottom, purpose: "probe", exempt: reason }, fn);
}

export function currentClassificationScope(): ClassificationCallScope | undefined {
  return storage.getStore();
}

let configSource: (() => LoadedClassificationPolicy) | undefined;

/**
 * Where a guarded runtime learns whether classification is on for a call made outside any scope: the
 * gateway sets it to its loaded config. Unset (the CLI, whose turns all run in a scope), such a call is
 * unchecked.
 */
export function setClassificationConfigSource(source: (() => LoadedClassificationPolicy) | undefined): void {
  configSource = source;
}

/**
 * The check a guarded runtime makes before it sends anything (§3.1): throws
 * ClassificationCallRefusedError, records the refusal on the scope, or returns. `model` is the
 * `provider/model` id the runtime was handed.
 */
export function checkClassifiedModelCall(model: string): void {
  const scope = storage.getStore();
  if (scope?.exempt) return;
  const loaded = scope?.loaded ?? configSource?.();
  if (!loaded || !loaded.enabled) return;
  const policy = loaded.policy;
  const refuse = (refusal: ClassificationCallRefusal): never => {
    if (scope) scope.refused = refusal;
    throw new ClassificationCallRefusedError(refusal, policy);
  };
  if (!scope) refuse({ model, level: policy.order.top, reasons: [], why: "no_scope" });
  if (scope!.closed) refuse({ model, level: scope!.level(), reasons: [...(scope!.reasons ?? [])], why: "closed" });
  // An invalid enabled block: nothing is sent.
  if (loaded.invalid) refuse({ model, level: policy.order.top, reasons: [], why: "uncleared" });
  const ticket = scope!.ticket;
  if (ticket !== undefined) {
    // The runtime half of the ticket check: minted by decide(), under this very policy.
    const check = verifyPolicyTicket(ticket, { destination: isPolicyTicket(ticket) ? ticket.destination : { kind: "model", id: model }, level: isPolicyTicket(ticket) ? ticket.level : policy.order.top }, policy);
    if (!check.ok) refuse({ model, level: scope!.level(), reasons: [...(scope!.reasons ?? [])], why: "forged_ticket" });
  }
  // The model actually called, against the level the scope carries now.
  const level = scope!.level();
  const decision = decide({
    flow: "model_call",
    destination: { kind: "model", id: model },
    level,
    labels: [],
    actor: { audience: "owner", agentId: "default", sessionKey: scope!.sessionKey ?? "", delegateChild: false },
    purpose: scope!.purpose,
  }, policy);
  if (decision.outcome !== "allow") refuse({ model, level: policy.order.levels[levelRank(policy.order, level)]!.id, reasons: [...(scope!.reasons ?? [])], why: "uncleared" });
}

/**
 * The backstop over a provider request's payload (§3.4 M3): detectors over everything the request
 * carries (the system prompt, history, tool results and tool-call arguments), with the scope's level,
 * against the model actually called. Content that entered the turn unlabelled is caught here. Returns
 * the refusal (the caller stops the request), or undefined.
 */
export function checkClassifiedPayload(model: string, payload: unknown): ClassificationCallRefusal | undefined {
  const scope = storage.getStore();
  if (!scope || scope.exempt || !scope.loaded.enabled) return undefined;
  const policy = scope.loaded.policy;
  // Every string the request carries, each scanned as itself (no JSON escapes between a value and its text).
  const strings: string[] = [];
  const seen = new Set<object>();
  const collect = (value: unknown, depth: number): boolean => {
    if (typeof value === "string") {
      strings.push(value);
      return true;
    }
    if (!value || typeof value !== "object") return true;
    if (seen.has(value) || depth > 64) return false;
    seen.add(value);
    for (const child of Array.isArray(value) ? value : Object.values(value as Record<string, unknown>)) if (!collect(child, depth + 1)) return false;
    return true;
  };
  if (!collect(payload, 0)) {
    // A request that can't be read whole can't be checked: it isn't sent.
    const refusal: ClassificationCallRefusal = { model, level: policy.order.top, reasons: [], why: "payload" };
    scope.refused = refusal;
    return refusal;
  }
  const text = strings.join("\n");
  const hits = detectClassified(text, policyDetectorOptions(policy));
  const detected = detectedLevel(policy, hits);
  if (!detected) return undefined;
  const level = maxLevel(policy.order, [detected], scope.level());
  const decision = decide({
    flow: "model_call",
    destination: { kind: "model", id: model },
    level,
    labels: [],
    actor: { audience: "owner", agentId: "default", sessionKey: scope.sessionKey ?? "", delegateChild: false },
    purpose: scope.purpose,
  }, policy);
  if (decision.outcome === "allow") return undefined;
  const refusal: ClassificationCallRefusal = {
    model,
    level,
    reasons: [...new Set(hits.filter((hit) => policy.detectors[hit.category]?.enabled).map((hit) => hit.category))],
    why: "payload",
  };
  scope.refused = refusal;
  return refusal;
}

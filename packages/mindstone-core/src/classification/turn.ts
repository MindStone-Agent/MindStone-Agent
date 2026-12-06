import type { MindStoneRuntimePaths } from "../paths/runtime.js";
import type { TranscriptEntry } from "../transcript/types.js";
import { appendClassificationEvent, type ClassificationEvent } from "./events.js";
import { levelName, levelRank, maxLevel } from "./levels.js";
import type { ClassificationCallScope } from "./scope.js";
import { destinationClearance } from "./policy.js";
import {
  buildTurnLedger,
  preflightTurn,
  storedEntryLabel,
  type LoadedClassificationPolicy,
  type PreflightActor,
  type PreflightOutcome,
  type TurnLedger,
} from "./ledger.js";
import { conversationHmac, raiseConversationLevel, readConversationSidecar, sidecarLevel } from "./sidecar.js";
import type { ClassificationLabelSource } from "./types.js";

/**
 * One turn's classification, as the gateway's route and core's chat turn both run it (#324 PR 2,
 * §3.2, §3.5): the ledger, the preflight decision, and for `pi-session` the conversation level.
 */
export type TurnClassification = {
  readonly loaded: LoadedClassificationPolicy;
  readonly ledger: TurnLedger;
  /** The ledger before a rewind takes anything back: the same as `ledger` unless the decision relied on one. */
  readonly fullLedger: TurnLedger;
  readonly outcome: PreflightOutcome;
  readonly history: "transcript" | "session";
  /** Who the turn is for. */
  readonly actor: PreflightActor;
  /**
   * The decision allows this model only because the turn's rewind takes earlier messages back: the
   * session must move, or the turn must not be sent (`pi-session` only).
   */
  readonly rewindRequired: boolean;
};

/**
 * The ledger and preflight for one turn. Undefined with classification off: the caller then does
 * exactly what it did before. A rewind (an edit or a regenerate on `pi-session`) is decided on the
 * conversation as it will be once the rewind settles, but only when the conversation as it is now
 * would not allow the same model: `rewindRequired` then tells the caller to refuse the turn if the
 * session doesn't move.
 */
export async function classifyTurn(input: {
  loaded: LoadedClassificationPolicy;
  sessionKey: string;
  history: "transcript" | "session";
  entries: readonly TranscriptEntry[];
  handoffText?: string;
  connectorContext?: string;
  model: string;
  actor: PreflightActor;
  purpose: string;
  fits?: (model: string) => boolean | Promise<boolean>;
  rewind?: { takenBack: readonly string[]; kept: readonly string[] };
  paths?: MindStoneRuntimePaths;
}): Promise<TurnClassification | undefined> {
  const { loaded } = input;
  if (!loaded.enabled) return undefined;
  const policy = loaded.policy;
  const options = { paths: input.paths };
  const sidecar = input.history === "session" && !loaded.invalid ? readConversationSidecar(input.sessionKey, options) : undefined;
  const ledgerAt = (rewind?: { takenBack: readonly string[]; kept: readonly string[] }): TurnLedger => buildTurnLedger({
    policy,
    history: input.history,
    entries: input.entries,
    sessionLevel: sidecar ? sidecarLevel(policy, sidecar, rewind) : undefined,
    handoffText: input.handoffText,
    connectorContext: input.connectorContext,
  });
  const base = { loaded, model: input.model, actor: input.actor, purpose: input.purpose, fits: input.fits };
  const ledger = ledgerAt();
  const outcome = await preflightTurn({ ...base, ledger });
  if (input.rewind && sidecar && outcome.outcome !== "allow") {
    const after = ledgerAt(input.rewind);
    if (levelRank(policy.order, after.level) < levelRank(policy.order, ledger.level)) {
      const afterOutcome = await preflightTurn({ ...base, ledger: after });
      // Refused either way: the refusal names the conversation's level as it is.
      if (afterOutcome.outcome === "refuse") return { loaded, ledger, fullLedger: ledger, outcome, history: input.history, actor: input.actor, rewindRequired: false };
      // The same model either way (a route to the same target): no need to depend on the rewind.
      if (outcome.outcome === "route" && afterOutcome.model === outcome.model) {
        return { loaded, ledger, fullLedger: ledger, outcome, history: input.history, actor: input.actor, rewindRequired: false };
      }
      return { loaded, ledger: after, fullLedger: ledger, outcome: afterOutcome, history: input.history, actor: input.actor, rewindRequired: true };
    }
  }
  return { loaded, ledger, fullLedger: ledger, outcome, history: input.history, actor: input.actor, rewindRequired: false };
}

/** The newest user entry's own label: what this turn adds, for the "allow with a detector hit" event (§6.1). */
function newestUserLabel(classified: TurnClassification, entries: readonly TranscriptEntry[]) {
  const user = [...entries].reverse().find((entry) => entry.role === "user");
  return user ? storedEntryLabel(classified.loaded.policy, user) : undefined;
}

/**
 * What a turn's decision leaves behind, apart from the transcript (the caller writes that, since it
 * knows the surface): for a sent turn, the conversation's level raised to the turn's (§3.3; read back
 * on `pi-session` only, and on any route it is what a connector conversation's reset finds); and one event for every route and refusal, and for an allow whose new message carried a
 * detector hit (§6.1). A conversation level that can't be written throws, so the caller doesn't send
 * a turn whose level the next turn wouldn't know; an event that can't be written is only logged.
 */
export function recordTurnClassification(input: {
  classified: TurnClassification;
  entries: readonly TranscriptEntry[];
  sessionKey: string;
  /** The newest user message as piSessionUserTextHash: the raise a later rewind can take back. */
  userTextHash?: string;
  runId?: string;
  /** What the raise is marked with, so a rewind settling in the same turn keeps it. Defaults to `runId`. */
  raiseToken?: string;
  surface: string;
  senderId?: string;
  persona?: string;
  rotationBase?: string;
  paths?: MindStoneRuntimePaths;
}): { event?: ClassificationEvent } {
  const { classified } = input;
  const policy = classified.loaded.policy;
  const outcome = classified.outcome;
  const options = { paths: input.paths };
  if (outcome.outcome !== "refuse") {
    // History stored before classification was on: recorded with no message hash, so no rewind lowers it.
    if (classified.ledger.legacy) raiseConversationLevel(policy, { sessionKey: input.sessionKey, level: classified.ledger.legacy.level, reasons: classified.ledger.legacy.reasons, surface: input.surface, rotationBase: input.rotationBase }, options);
    // What this turn adds, under its message's hash. The level it inherits stays with the raises it came from.
    raiseConversationLevel(policy, {
      sessionKey: input.sessionKey,
      level: classified.ledger.added.level,
      reasons: classified.ledger.added.reasons,
      userTextHash: input.userTextHash,
      runId: input.raiseToken ?? input.runId,
      surface: input.surface,
      rotationBase: input.rotationBase,
    }, options);
  } else if (input.rotationBase) {
    // A refused connector turn raises nothing (nothing was sent), but the conversation is recorded so
    // an admin's reset can find it: on the `pi` route its refused message keeps it refused (§3.3).
    try {
      raiseConversationLevel(policy, { sessionKey: input.sessionKey, level: policy.defaultLevel, reasons: [], surface: input.surface, rotationBase: input.rotationBase }, options);
    } catch (error) {
      console.warn(`[mindstone] a refused connector conversation could not be recorded for a reset: ${error instanceof Error ? error.message : String(error)}`);
    }
  }
  const userLabel = newestUserLabel(classified, input.entries);
  const detectorHit = Boolean(userLabel?.reasons?.length) || userLabel?.by === "detector";
  if (outcome.outcome === "allow" && !detectorHit) return {};
  try {
    const labelSources = [...new Set(classified.ledger.labels.map((label) => label.by))] as ClassificationLabelSource[];
    const event = appendClassificationEvent({
      flow: "model_call",
      outcome: outcome.outcome,
      level: outcome.level,
      reasons: [...outcome.reasons],
      labelSources,
      destination: { kind: "model", id: outcome.outcome === "refuse" ? outcome.requestedModel : outcome.model },
      ...(outcome.outcome === "route" ? { requestedModel: outcome.requestedModel } : {}),
      purpose: "chat_reply",
      actor: {
        ...(classified.actor.userId ? { userId: classified.actor.userId } : {}),
        audience: classified.actor.audience,
        agentId: classified.actor.agentId,
        ...(input.persona ? { persona: input.persona } : {}),
        surface: input.surface,
        ...(input.senderId ? { senderId: input.senderId } : {}),
      },
      conversation: conversationHmac(input.sessionKey, options),
      ...(input.runId ? { runId: input.runId } : {}),
      // An approval outcome refuses until approval exceptions land (PR 10): the rule id says it was the approval rule.
      ruleId: outcome.outcome === "refuse" && outcome.why === "approval_pending" ? `${outcome.ruleId}.approval` : outcome.ruleId,
    }, options);
    return { event };
  } catch (error) {
    console.warn(`[mindstone] a classification event could not be written: ${error instanceof Error ? error.message : String(error)}`);
    return {};
  }
}

const LOCKS = new Map<string, Promise<void>>();

/**
 * Runs a turn's classification (the ledger read, preflight and the level it records) one at a time
 * per session (#324 PR 2): a second turn on the same conversation decides only once the first has
 * recorded its level, so it never reads a level that is about to rise and sends the raised content on
 * to a model that isn't cleared for it.
 */
export async function withConversationClassificationLock<T>(sessionKey: string, work: () => Promise<T>): Promise<T> {
  const previous = LOCKS.get(sessionKey) ?? Promise.resolve();
  let release!: () => void;
  const held = new Promise<void>((resolve) => { release = resolve; });
  const chained = previous.then(() => held);
  LOCKS.set(sessionKey, chained);
  await previous;
  try {
    return await work();
  } finally {
    release();
    if (LOCKS.get(sessionKey) === chained) LOCKS.delete(sessionKey);
  }
}

/**
 * Request metadata key: a function the Pi providers call with the model they actually resolved, just
 * before anything is sent (inside the Pi session's file lock on `pi-session`, after any rewind). It
 * throws ClassificationModelCheckError to stop the turn. Request bodies can't carry it (keys starting
 * `__mindstone` are dropped).
 */
export const CLASSIFICATION_MODEL_CHECK_METADATA_KEY = "__mindstoneClassificationCheck";

export type ClassificationModelCheck = (input: { model: string; rewound: boolean }) => void;

/** The model a turn would actually reach isn't cleared for what the conversation now holds: nothing was sent. */
export class ClassificationModelCheckError extends Error {
  readonly level: string;
  readonly model: string;
  constructor(level: string, model: string) {
    super(`the model this turn would reach (${model}) isn't cleared for the conversation's level (${level}), so nothing was sent`);
    this.name = "ClassificationModelCheckError";
    this.level = level;
    this.model = model;
  }
}

/**
 * The last check before a turn is sent (§3.2, §3.3): the model Pi actually resolved (it answers an id
 * it doesn't know on its default model) against the turn's level and the conversation's level as it
 * is now, which a concurrent turn may have raised since preflight. With a settled-in rewind, the
 * taken-back messages' raises don't count.
 */
export function classificationModelCheck(input: {
  classified: TurnClassification;
  sessionKey: string;
  rewind?: { takenBack: readonly string[]; kept: readonly string[] };
  paths?: MindStoneRuntimePaths;
}): ClassificationModelCheck {
  const { classified } = input;
  const policy = classified.loaded.policy;
  return ({ model, rewound }) => {
    const levels = [classified.ledger.level];
    if (classified.history === "session") {
      const now = sidecarLevel(policy, readConversationSidecar(input.sessionKey, { paths: input.paths }), rewound ? input.rewind : undefined);
      if (now) levels.push(now.level);
    }
    const level = maxLevel(policy.order, levels, policy.defaultLevel);
    if (levelRank(policy.order, level) > levelRank(policy.order, destinationClearance(policy, { kind: "model", id: model }).level)) {
      throw new ClassificationModelCheckError(level, model);
    }
  };
}

/**
 * A background job that reads a classified turn (memory learning, the working note: §3.4 M8, M11):
 * skipped when the turn's level is above `memory.maxLevel` (memory doesn't take it) or above what a
 * model the job would call is cleared for (the decision model, the writer); otherwise the scope its
 * model calls run in. Off, neither: the job runs as before.
 */
export function backgroundClassification(input: {
  classified?: TurnClassification;
  models: readonly (string | undefined)[];
  purpose: string;
  sessionKey: string;
  memoryCap: boolean;
}): { skip?: string; scope?: ClassificationCallScope } {
  const { classified } = input;
  if (!classified) return {};
  const policy = classified.loaded.policy;
  const level = maxLevel(policy.order, [classified.fullLedger.level, classified.ledger.level], policy.defaultLevel);
  const name = levelName(policy.order, level);
  if (input.memoryCap && levelRank(policy.order, level) > levelRank(policy.order, policy.memoryMaxLevel)) {
    return { skip: `the turn holds ${name} data, above what memory keeps (${levelName(policy.order, policy.memoryMaxLevel)}, classification.memory.maxLevel)` };
  }
  for (const model of input.models) {
    if (!model) continue;
    if (levelRank(policy.order, level) > levelRank(policy.order, destinationClearance(policy, { kind: "model", id: model }).level)) {
      return { skip: `${model} isn't cleared for ${name} data` };
    }
  }
  return { scope: { loaded: classified.loaded, level: () => level, reasons: [...classified.ledger.reasons], purpose: input.purpose, sessionKey: input.sessionKey } };
}

/**
 * Pi's resources with classification on (§3.1): no discovered extensions (arbitrary code with network
 * and model access), no configured extension paths and no context files (unlabelled system prompt).
 * MindStone's own extension factories still load. Off: nothing, so the options stay as configured.
 */
export function classificationPiResourceOverrides(loaded: LoadedClassificationPolicy): { noDiscoveredExtensions?: true; additionalExtensionPaths?: string[]; noContextFiles?: true } {
  return loaded.enabled ? { noDiscoveredExtensions: true, additionalExtensionPaths: [], noContextFiles: true } : {};
}

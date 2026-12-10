import type { MindStoneConfig } from "../config/types.js";
import { CLASSIFICATION_ROUTE_NOTE_START } from "../channels/gateway-notes.js";
import type { TranscriptClassification, TranscriptEntry } from "../transcript/types.js";
import { resolveClassificationPolicy, type ClassificationPolicy } from "./config.js";
import { detectClassified, detectedLevel, policyDetectorOptions } from "./detectors.js";
import { levelName, levelRank, maxLevel } from "./levels.js";
import { decide, destinationClearance } from "./policy.js";
import type {
  ClassificationAudience,
  ClassificationLabel,
  ClassificationLabelSource,
  PolicyRequest,
  PolicyTicket,
} from "./types.js";

/**
 * The turn ledger, preflight and notices (#324 PR 2, DATA_CLASSIFICATION_DESIGN.md §3.2, §3.3, §4.3).
 * Pure apart from decide() minting tickets: the conversation sidecar, the event file and the
 * transcript are written by the callers (sidecar.ts, events.ts, the gateway and core's chat turn).
 */

/** What resolving a loaded config's `classification` block came to. */
export type LoadedClassificationPolicy = {
  /** The policy decide() and every ticket check must use: the same object for the whole loaded config. */
  readonly policy: ClassificationPolicy;
  /** On, and the block validated. */
  readonly enabled: boolean;
  /** `enabled: true`, but the block doesn't validate: every model call is refused until it is fixed. */
  readonly invalid?: { readonly errors: readonly string[] };
};

const OFF_POLICY = (() => {
  const resolved = resolveClassificationPolicy(undefined);
  if (!resolved.ok) throw new Error("the default classification policy doesn't validate");
  return resolved.policy;
})();
const OFF: LoadedClassificationPolicy = Object.freeze({ policy: OFF_POLICY, enabled: false });
/**
 * The policy entries are labelled with while an `enabled: true` block doesn't validate: every turn is
 * refused then, and whatever is stored meanwhile is labelled at the top level (an id a later level set
 * doesn't hold also counts as its top), so fixing the config never lets it out at a lower level.
 */
const INVALID_LABEL_POLICY = (() => {
  const resolved = resolveClassificationPolicy({ enabled: true, defaultLevel: OFF_POLICY.order.top });
  if (!resolved.ok) throw new Error("the invalid-config label policy doesn't validate");
  return resolved.policy;
})();
const LOADED = new WeakMap<object, LoadedClassificationPolicy>();

/**
 * One policy per loaded config (PR 1's ticket rule): the first call for a config object resolves
 * its `classification` block, and every later call for the same object returns the same policy, so
 * a ticket decide() mints under it is good wherever that config is in use. No block, or a block that
 * is off: the shared off policy, under which nothing changes.
 */
export function classificationPolicyFor(config: MindStoneConfig | undefined): LoadedClassificationPolicy {
  if (!config || config.classification === undefined) return OFF;
  const cached = LOADED.get(config);
  if (cached) return cached;
  const resolved = resolveClassificationPolicy(config.classification);
  const raw = config.classification as unknown;
  const askedOn = typeof raw === "object" && raw !== null && (raw as { enabled?: unknown }).enabled === true;
  let loaded: LoadedClassificationPolicy;
  if (resolved.ok) loaded = resolved.policy.enabled ? Object.freeze({ policy: resolved.policy, enabled: true }) : Object.freeze({ policy: resolved.policy, enabled: false });
  // An admin turned it on with a block that doesn't validate: nothing is sent until it's fixed (doctor
  // fails it too). A block that is off and invalid changes nothing.
  else loaded = askedOn ? Object.freeze({ policy: INVALID_LABEL_POLICY, enabled: true, invalid: Object.freeze({ errors: Object.freeze([...resolved.errors]) }) }) : OFF;
  LOADED.set(config, loaded);
  return loaded;
}

function uniq(values: Iterable<string>): string[] {
  return [...new Set(values)];
}

/**
 * The label for one piece of content as it is written (§1.2, §2.5): the floor (the user's pick, the
 * inject or host level, a zone) raised by the detectors over its text. Undefined when classification
 * is off, so nothing is written. Detectors never lower a level, and a floor the policy doesn't know
 * counts as the top level.
 */
export function labelEntry(
  policy: ClassificationPolicy,
  input: { text?: string; floor?: string; by?: ClassificationLabelSource; reasons?: readonly string[] },
): ClassificationLabel | undefined {
  if (!policy.enabled) return undefined;
  const order = policy.order;
  const base = maxLevel(order, input.floor === undefined ? [] : [input.floor], policy.defaultLevel);
  const hits = input.text ? detectClassified(input.text, policyDetectorOptions(policy)) : [];
  const detected = detectedLevel(policy, hits);
  const reasons = uniq([...(input.reasons ?? []), ...hits.filter((hit) => policy.detectors[hit.category]?.enabled).map((hit) => hit.category)]);
  const level = detected ? maxLevel(order, [detected], base) : base;
  const by: ClassificationLabelSource = detected && levelRank(order, detected) > levelRank(order, base) ? "detector" : (input.by ?? "default");
  return { level, by, ...(reasons.length ? { reasons } : {}) };
}

/**
 * An entry's stored label, read defensively: the field is written by the gateway only, but the file
 * is on disk. An entry with no label was stored before classification was on: `legacyLevel` (§7).
 */
export function storedEntryLabel(policy: ClassificationPolicy, entry: Pick<TranscriptEntry, "classification">): ClassificationLabel {
  const raw = entry.classification as unknown;
  if (typeof raw === "object" && raw !== null && typeof (raw as { level?: unknown }).level === "string") {
    const record = raw as TranscriptClassification;
    const reasons = Array.isArray(record.reasons) ? record.reasons.filter((reason): reason is string => typeof reason === "string") : [];
    return { level: record.level, by: typeof record.by === "string" ? record.by : "default", ...(reasons.length ? { reasons } : {}) };
  }
  return { level: policy.legacyLevel, by: "default" };
}

/**
 * An entry's label for the ledger: its stored label, or for an entry with none (stored before
 * classification was on, or by a writer that doesn't label) `legacyLevel` raised by detectors over its
 * text, so an unlabelled message still can't carry a credential past preflight.
 */
function ledgerEntryLabel(policy: ClassificationPolicy, entry: TranscriptEntry): ClassificationLabel {
  if (entry.classification !== undefined) return storedEntryLabel(policy, entry);
  const text = [entry.text ?? "", typeof entry.content === "string" ? entry.content : ""].join("\n");
  return labelEntry(policy, { text, floor: policy.legacyLevel }) ?? { level: policy.legacyLevel, by: "default" };
}

/**
 * The level an auto-compact handoff is recorded at (§2.3): the turn's level before any rewind, raised
 * to every entry its tail can copy. The tail is copied from the transcript, which still holds refused
 * and taken-back messages that the conversation's level on `pi-session` no longer counts.
 */
export function handoffLevelFor(policy: ClassificationPolicy, turnLevel: string, entries: readonly TranscriptEntry[]): string {
  return maxLevel(policy.order, entries.filter((entry) => entry.role !== "event").map((entry) => ledgerEntryLabel(policy, entry).level), turnLevel);
}

/** The level a handoff was written at (its "- Classification: …" line), if it records one. */
export function handoffClassificationLevel(text: string): string | undefined {
  // Only the handoff's own Trigger section: a line in the transcript tail below must not set it.
  const head = text.split("\n## Prompt window")[0] ?? "";
  return /^- Classification: (\S+)\s*$/m.exec(head)?.[1];
}

export type TurnLedger = {
  /** The highest level of everything the turn must send (required content, §3.2). */
  readonly level: string;
  readonly labels: readonly ClassificationLabel[];
  readonly reasons: readonly string[];
  /**
   * What this turn adds to the conversation, without the level it inherits from the conversation's
   * stored level: what its raise records, so a rewind that takes an earlier message back isn't undone
   * by a later turn re-recording that message's level under its own hash.
   */
  readonly added: { readonly level: string; readonly reasons: readonly string[] };
  /** `pi-session`: the level of history stored before classification was on (no raise holds it, and no rewind may lower it). */
  readonly legacy?: { readonly level: string; readonly reasons: readonly string[] };
};

/**
 * The required content of a turn and its level (§3.2):
 * - `history: "transcript"` (the `pi` route and the mock provider, whose window is built from the
 *   transcript every turn): every stored user, assistant, system and tool entry's label (an entry
 *   with none: `legacyLevel` and detectors). It is conservative: the window may leave some out.
 * - `history: "session"` (`pi-session`, where Pi sends its own session file): the conversation's
 *   stored high-water level (§3.3) stands for the labelled history, and the turn adds: every entry
 *   since the last reply or refusal (this turn's messages), the user entry Pi takes as its prompt
 *   (the newest with text, `buildPiSessionPromptParts`' rule), the newest entry with text, the system
 *   entries (sent as system prompt every turn), and every unlabelled entry (stored before
 *   classification was on: its content may be in the session with no raise for it). A refused
 *   message never entered the session, so it doesn't hold the conversation; an edit lowers the
 *   high-water level only as the rewind settles.
 * - the handoff being replayed (its recorded level, raised by detectors over its text), the
 *   connector's quoted history (detectors), and the agent files (`defaultLevel`, §2.6).
 * Undefined levels and labels the policy doesn't know count as the top level.
 */
export function buildTurnLedger(input: {
  policy: ClassificationPolicy;
  history: "transcript" | "session";
  entries: readonly TranscriptEntry[];
  sessionLevel?: { level: string; reasons?: readonly string[] };
  handoffText?: string;
  connectorContext?: string;
}): TurnLedger {
  const { policy } = input;
  // What the turn adds, the history stored before classification (pi-session), and the conversation's stored level.
  const labels: ClassificationLabel[] = [];
  const legacyLabels: ClassificationLabel[] = [];
  const inherited: ClassificationLabel[] = [];
  const content = input.entries.filter((entry) => entry.role !== "event");
  if (input.history === "transcript") {
    for (const entry of content) labels.push(ledgerEntryLabel(policy, entry));
  } else {
    const picked = new Set<TranscriptEntry>();
    const hasText = (entry: TranscriptEntry): boolean => Boolean(entry.text?.trim()) || typeof entry.content === "string";
    // Pi's prompt is the newest user message with text, else the newest message with text.
    const latestUser = [...content].reverse().find((entry) => entry.role === "user" && hasText(entry));
    const latestText = [...content].reverse().find(hasText);
    if (latestUser) picked.add(latestUser);
    if (latestText) picked.add(latestText);
    // This turn's messages: everything after the last reply, or after the last refusal (whose messages never
    // went in). A refusal is the gateway's: labelled, which no client-written entry can be.
    const anchor = input.entries.reduce((at, entry, index) => (entry.role === "assistant" || (entry.role === "event" && entry.metadata?.event === "classification_decision" && entry.classification !== undefined) ? index : at), -1);
    for (const entry of input.entries.slice(anchor + 1)) if (entry.role !== "event") picked.add(entry);
    for (const entry of content) if (entry.role === "system") picked.add(entry);
    for (const entry of picked) labels.push(ledgerEntryLabel(policy, entry));
    for (const entry of content) if (entry.classification === undefined && !picked.has(entry)) legacyLabels.push(ledgerEntryLabel(policy, entry));
    if (input.sessionLevel) inherited.push({ level: input.sessionLevel.level, by: "inherited", ...(input.sessionLevel.reasons?.length ? { reasons: [...input.sessionLevel.reasons] } : {}) });
  }
  if (input.handoffText !== undefined) {
    const recorded = handoffClassificationLevel(input.handoffText) ?? policy.legacyLevel;
    const label = labelEntry(policy, { text: input.handoffText, floor: recorded, by: "inherited" });
    if (label) labels.push(label);
  }
  if (input.connectorContext) {
    const label = labelEntry(policy, { text: input.connectorContext });
    if (label) labels.push(label);
  }
  const all = [...labels, ...legacyLabels, ...inherited];
  const level = maxLevel(policy.order, all.map((label) => label.level), policy.defaultLevel);
  const summary = (list: ClassificationLabel[]) => ({ level: maxLevel(policy.order, list.map((label) => label.level), policy.defaultLevel), reasons: uniq(list.flatMap((label) => label.reasons ?? [])) });
  return {
    level,
    labels: all,
    reasons: uniq(all.flatMap((label) => label.reasons ?? [])),
    added: summary(labels),
    ...(legacyLabels.length ? { legacy: summary(legacyLabels) } : {}),
  };
}

/** Why a turn was refused at preflight. */
export type PreflightRefusal =
  /** The model isn't cleared and the level's outcome is `refuse` (or a `redact` that can't drop required content). */
  | "uncleared"
  /** The level's outcome is `approval`, which behaves as `refuse` until approval exceptions land (PR 10). */
  | "approval_pending"
  /** `route` found cleared models, but none whose context window fits the conversation. */
  | "no_fit"
  /** Classification is on with a block that doesn't validate. */
  | "invalid_config";

export type PreflightOutcome =
  | { outcome: "allow"; model: string; ticket: PolicyTicket; level: string; reasons: readonly string[]; ruleId: string }
  | { outcome: "route"; model: string; requestedModel: string; ticket: PolicyTicket; level: string; reasons: readonly string[]; ruleId: string }
  | { outcome: "refuse"; requestedModel: string; why: PreflightRefusal; level: string; reasons: readonly string[]; ruleId: string };

export type PreflightActor = { audience: ClassificationAudience; userId?: string; agentId: string; sessionKey: string; delegateChild: boolean };

/**
 * Preflight (§3.2): may this turn's required content go to `model`? One decide() call for the chosen
 * model; on `route`, the level's `routeTo` models in order, each decided on its own (so its ticket is
 * minted under the same policy) and kept only when `fits` says its context window takes the
 * conversation. `redact` can't drop required content and `approval` waits for PR 10: both refuse.
 * With classification off it allows, with a ticket, and nothing else happens.
 */
export async function preflightTurn(input: {
  loaded: LoadedClassificationPolicy;
  ledger: TurnLedger;
  model: string;
  actor: PreflightActor;
  purpose: string;
  /** Whether a route target's context window takes the conversation. Absent: every target fits. */
  fits?: (model: string) => boolean | Promise<boolean>;
}): Promise<PreflightOutcome> {
  const { loaded, ledger } = input;
  const policy = loaded.policy;
  if (loaded.invalid) {
    return { outcome: "refuse", requestedModel: input.model, why: "invalid_config", level: policy.order.top, reasons: [], ruleId: "classification.invalid" };
  }
  const request = (model: string): PolicyRequest => ({
    flow: "model_call",
    destination: { kind: "model", id: model },
    level: ledger.level,
    labels: [...ledger.labels],
    actor: input.actor,
    purpose: input.purpose,
  });
  const decision = decide(request(input.model), policy);
  const level = policy.order.levels[levelRank(policy.order, ledger.level)]!.id;
  const reasons = ledger.reasons;
  if (decision.outcome === "allow") {
    return { outcome: "allow", model: input.model, ticket: decision.ticket, level, reasons, ruleId: destinationClearance(policy, { kind: "model", id: input.model }).ruleId };
  }
  const outcome = Object.hasOwn(policy.outcomes, level) ? policy.outcomes[level] : undefined;
  const ruleId = outcome ? `outcomes.${level}` : destinationClearance(policy, { kind: "model", id: input.model }).ruleId;
  const refusal = (why: PreflightRefusal): PreflightOutcome => ({ outcome: "refuse", requestedModel: input.model, why, level, reasons, ruleId });
  if (decision.outcome === "route") {
    let sawCleared = false;
    for (const candidate of outcome?.routeTo ?? [decision.to]) {
      const candidateDecision = decide(request(candidate), policy);
      if (candidateDecision.outcome !== "allow") continue;
      sawCleared = true;
      if (input.fits && !(await input.fits(candidate))) continue;
      return { outcome: "route", model: candidate, requestedModel: input.model, ticket: candidateDecision.ticket, level, reasons, ruleId };
    }
    // Nothing cleared fits: the level's `else` applies, and `approval` refuses until PR 10.
    if (outcome?.else === "approval") return refusal("approval_pending");
    return refusal(sawCleared ? "no_fit" : "uncleared");
  }
  if (decision.outcome === "approval") return refusal("approval_pending");
  // `refuse`, and `redact`, which can't leave required content out (§3.2).
  return refusal("uncleared");
}

const REASON_PHRASES: Record<string, string> = {
  credential: "a credential",
  payment_card: "a payment card number",
  us_ssn: "a social security number",
  iban: "a bank account number",
};

function reasonPhrase(reasons: readonly string[]): string {
  const phrases = uniq(reasons.map((reason) => (Object.hasOwn(REASON_PHRASES, reason) ? REASON_PHRASES[reason] : undefined)).filter((phrase): phrase is string => Boolean(phrase)));
  if (phrases.length === 0) return "";
  if (phrases.length === 1) return phrases[0]!;
  return `${phrases.slice(0, -1).join(", ")} and ${phrases[phrases.length - 1]}`;
}

/** Where a notice is shown, which decides the way out it offers (§3.3). */
export type ClassificationNoticeSurface = "console" | "connector" | "rest" | "cli";

/** The surface a turn's source names: the Console's OpenAI-compatible API, a connector, the CLI, or the gateway's own REST and RPC. */
export function noticeSurfaceOf(substrate: string | undefined): ClassificationNoticeSurface {
  if (substrate === "openai") return "console";
  if (substrate?.startsWith("connector:")) return "connector";
  if (substrate === "mindstone-chat" || substrate === "mindstone-cli" || substrate === "mindstone-tui" || substrate === "cli") return "cli";
  return "rest";
}

const WAY_OUT: Record<ClassificationNoticeSurface, string> = {
  console: "Edit the message to take it out, or start a new conversation.",
  // A connector conversation is one permanent session: it can't be started again (§3.3).
  connector: "Send it again without that content. If this conversation already holds it, an admin can reset the conversation's level.",
  rest: "Send it again without that content, or use a new session.",
  cli: "Send it again without that content, or use a new session.",
};

/**
 * The gateway-written line for the user (§4.3). It names levels, detector categories and model ids,
 * never the content. Undefined for `allow`. A route notice is a note after the reply, in brackets like
 * the approvals note; a refusal is the whole reply.
 */
export function classificationNoticeText(policy: ClassificationPolicy, outcome: PreflightOutcome, surface: ClassificationNoticeSurface): string | undefined {
  if (outcome.outcome === "allow") return undefined;
  const name = levelName(policy.order, outcome.level);
  if (outcome.outcome === "route") {
    return `${CLASSIFICATION_ROUTE_NOTE_START}${name} data, which ${outcome.requestedModel} isn't cleared for, so ${outcome.model} answered.)`;
  }
  const holds = reasonPhrase(outcome.reasons);
  const what = holds ? `This contains ${holds} (${name})` : `This conversation holds ${name} data`;
  switch (outcome.why) {
    case "invalid_config":
      return "Not sent. Data classification is turned on but its settings are invalid, so no message is sent to any model until an admin fixes the classification settings (`mindstone doctor` shows what is wrong and how to fix it).";
    case "approval_pending":
      return `Not sent. ${what}, and sending ${name} data to ${outcome.requestedModel} needs an admin's approval. Approvals for classified data aren't available yet, so for now it is refused. ${WAY_OUT[surface]}`;
    case "no_fit":
      return `Not sent. ${what}, which ${outcome.requestedModel} isn't cleared for, and no model cleared for ${name} data can take a conversation this long. ${WAY_OUT[surface]}`;
    case "uncleared":
    default:
      return `Not sent. ${what}, and ${outcome.requestedModel} isn't cleared for ${name} data. ${WAY_OUT[surface]}`;
  }
}

/** The `mindstone.classification` object an API response carries beside the text (§4.3). */
export function classificationResponseField(outcome: PreflightOutcome): { outcome: "allow" | "route" | "refuse"; level: string; model: string; requestedModel?: string; reasons: string[] } {
  return {
    outcome: outcome.outcome,
    level: outcome.level,
    model: outcome.outcome === "refuse" ? outcome.requestedModel : outcome.model,
    ...(outcome.outcome === "route" ? { requestedModel: outcome.requestedModel } : {}),
    reasons: [...outcome.reasons],
  };
}

/**
 * The automatic use check (#199 part 1): after an owner's reply, the decision model is asked of each memory the turn
 * put in front of the agent (auto-recall injected it, the agent's memory search showed it, or the agent read it)
 * whether the reply used it and depended on it. Only a certain yes to both counts as a use (hits +1 and
 * last_applied = now, under the shared use cap: experiential-weights.ts), and not when the owner's own typed words
 * already hold what the reply took from the memory (an echo). Anything else changes nothing. It doesn't decrement.
 *
 * - One request per memory (the Definition's questions share one group): the state is the owner's own typed words,
 *   that memory with its label (the text the agent was shown), and the reply. No other memory is in it.
 * - `contradicted` (does the owner's message contradict or replace this memory?) is asked in the same request and
 *   recorded on the turn's event only: it changes no weight (a flag for later review).
 * - On by default per decision model: with `memory.experientialWeighting.enabled` absent, it runs only when the
 *   decision model's digest (Ollama's /api/tags) is one the labeled probe sets passed on (the shared table,
 *   decision/measured-digests.ts).
 *   `enabled` true turns it on by hand (the advanced-settings permission); false turns it off.
 */
import type { MindStoneConfig } from "../config/index.js";
import type { MindStoneRuntimePaths } from "../paths/runtime.js";
import { defineDecision, type DecisionDefinition } from "../decision/definition.js";
import { type DecisionModelTarget, type OllamaDigestReading } from "../decision/model.js";
import { MEASURED_DIGESTS, measuredDigestStatus, readModelDigest, type MeasuredDigest, type MeasuredDigestLive, type MeasuredDigestStatus } from "../decision/measured-digests.js";
import { decisionRunProblem, type DecisionRun } from "../decision/runner.js";
import { decisionModelSettings } from "./learning.js";
import { recallCandidateMemoryText, recallCheckBounded } from "./recall-check.js";
import { redactSecrets } from "./redact.js";
import { textHolds } from "./text-holds.js";
import { useCheckMalformedParent, useCheckSectionListed, useCheckSwitchListed, useCheckSwitchOf } from "./use-check-switch.js";
import { USE_CHECK_FEATURE, useCheckDigestPassed, useCheckMeasurements, useCheckParameters, type UseCheckGroup } from "./use-check-measurements.js";

/** The most of the reply a request carries (masked first); over it, its head and tail. */
export const WEIGHTING_REPLY_MAX_CHARS = 4_000;
export const WEIGHTING_REPLY_HEAD_CHARS = 2_800;
export const WEIGHTING_REPLY_TAIL_CHARS = 1_000;
/** One memory's request (background, one memory at a time). */
export const WEIGHTING_DECISION_TIMEOUT_MS = 60_000;
/** At most this many memories asked about per turn (auto-recall injects at most memory.recall.maxResults, 8 by default). */
export const WEIGHTING_MAX_MEMORIES = 12;

const PREAMBLE =
  "The owner typed owner_message to their assistant, and the assistant answered with reply. memory is one note from the assistant's memory that was put in front of the assistant for this answer: its first line, when it has one before a blank line, says what the note is or where it comes from, and the rest is the note (perhaps a part of a longer one).";

export const EXPERIENTIAL_WEIGHTING_DEFINITION: DecisionDefinition = defineDecision({
  name: "experiential_weighting",
  version: 1,
  questions: [
    {
      id: "used",
      type: "noul",
      instructions: `${PREAMBLE} Did the reply use this memory: does the reply state, apply or act on something this memory says? Sharing a topic or a word with it is not using it, and neither is only matching its tone.`,
      criteria: { true: "Yes: the reply states, applies or acts on something the memory says.", false: "No: the reply does not use what the memory says (it ignores it, uses something else, or only shares a topic)." },
      needs: ["owner_message", "memory", "reply"],
      group: "memory",
      abstainBelow: 0.8,
    },
    {
      id: "depended",
      type: "noul",
      instructions: `${PREAMBLE} Would the reply have been worse or wrong without this memory: does the reply hold something the owner needed that came from this memory and not from owner_message or general knowledge?`,
      criteria: { true: "Yes: without this memory the reply would have been worse or wrong.", false: "No: the reply would have been as good without it." },
      needs: ["owner_message", "memory", "reply"],
      group: "memory",
      // Chosen on the calibration set by chooseDependedBand (scripts/probe-score.mjs), from recorded answers at commit
      // d7d1e11c: the only candidate digest (tev1 7954dce22bc6) had no false use at 0.55 or above in either run.
      abstainBelow: 0.6,
    },
    {
      id: "contradicted",
      type: "noul",
      instructions: `${PREAMBLE} Does owner_message contradict this memory or replace what it says (a change, a correction, something no longer true)?`,
      criteria: { true: "Yes: the owner's message contradicts or replaces the memory.", false: "No: the owner's message does not contradict or replace it." },
      needs: ["owner_message", "memory"],
      group: "memory",
      abstainBelow: 0.8,
    },
  ],
});

/**
 * The echo threshold: a use the model found is not counted when the owner's typed words hold at least this share of
 * the words the reply shares with the memory (textHolds). Chosen on the calibration set
 * (scripts/calibration-sets/experiential-weighting.json) by chooseEchoThreshold in scripts/probe-score.mjs: one
 * grid step above the lowest grid value at which no gold use there is an echo.
 */
export const USE_CHECK_ECHO_THRESHOLD = 0.8;

/** What the measured table is bound to: the Definition's hash, its bands and the echo threshold, as the code runs now. */
export function useCheckLive(): { hash: string; bands: { used: number; depended: number }; echoThreshold: number } {
  const band = (id: string) => EXPERIENTIAL_WEIGHTING_DEFINITION.questions.find((q) => q.id === id)!.abstainBelow;
  return { hash: EXPERIENTIAL_WEIGHTING_DEFINITION.hash, bands: { used: band("used"), depended: band("depended") }, echoThreshold: USE_CHECK_ECHO_THRESHOLD };
}

export { useCheckSwitchOf, useCheckSwitchListed, useCheckSectionListed, useCheckMalformedParent };
/**
 * The switch: "on" (true, by hand), "off" (false, a value not listed, or a level above it, `memory` or
 * `memory.experientialWeighting`, that is present but isn't an object) or "default" (absent or "default").
 */
export function experientialWeightingSwitch(config: MindStoneConfig | undefined): "on" | "off" | "default" {
  if (useCheckMalformedParent(config)) return "off";
  return useCheckSwitchOf(config?.memory?.experientialWeighting?.enabled);
}
/** Whether the switch is on by hand (`enabled` true). */
export function experientialWeightingOn(config: MindStoneConfig | undefined): boolean {
  return experientialWeightingSwitch(config) === "on";
}
export const EXPERIENTIAL_WEIGHTING_OFF_REASON = "the automatic use check is turned off: memory.experientialWeighting.enabled is false";

export type ExperientialWeightingSettings = {
  /** Whether it may run: not switched off, and a decision model set that passes the checks needing no network. */
  on: boolean;
  /** With `on`: the switch is absent, so each job runs only when the decision model's digest is a measured one. */
  byDefault?: boolean;
  reason?: string;
  /** The switch, or the section holding it, holds a value the docs don't list (shown bounded, as JSON): read as off, and doctor warns. */
  unlistedSwitch?: string;
  decisionModel?: string;
  decision?: DecisionModelTarget;
  refused?: { reason: string; fix: string };
};

/** A switch value as doctor and the reason show it: JSON, at most 40 characters. */
function shownSwitchValue(value: unknown): string {
  let shown: string;
  try {
    shown = JSON.stringify(value) ?? String(value);
  } catch {
    shown = typeof value;
  }
  return shown.length > 40 ? `${shown.slice(0, 39)}…` : shown;
}

/** Whether the automatic use check may run (see `on`), and why not. A default one still needs a measured digest. */
export function experientialWeightingSettings(config: MindStoneConfig | undefined, paths?: MindStoneRuntimePaths): ExperientialWeightingSettings {
  const configured = typeof config?.routing?.backgroundDecisionModel === "string" && config.routing.backgroundDecisionModel.trim() ? config.routing.backgroundDecisionModel.trim() : undefined;
  const base = configured ? { decisionModel: configured } : {};
  const toggle = experientialWeightingSwitch(config);
  const parent = useCheckMalformedParent(config);
  if (toggle === "off" && parent) {
    const shown = shownSwitchValue(parent.value);
    return { on: false, reason: `the automatic use check is off: ${parent.path} is ${shown}, which isn't an object (it holds the switch, as memory.experientialWeighting.enabled true, false or "default"; any other value there is off)`, unlistedSwitch: `${parent.path} ${shown}`, ...base };
  }
  const enabled = config?.memory?.experientialWeighting?.enabled as unknown;
  if (toggle === "off" && !useCheckSwitchListed(enabled)) {
    const shown = shownSwitchValue(enabled);
    return { on: false, reason: `the automatic use check is off: memory.experientialWeighting.enabled is ${shown}, which isn't true, false or "default" (only true turns it on by hand; absent or "default" is the per-digest default; any other value is off)`, unlistedSwitch: shown, ...base };
  }
  if (toggle === "off") return { on: false, reason: EXPERIENTIAL_WEIGHTING_OFF_REASON, ...base };
  const decision = decisionModelSettings(config, paths);
  if (!decision) return { on: false, reason: "no background decision model is set (routing.backgroundDecisionModel)", ...base };
  if (decision.refused) return { on: false, reason: `the decision model ${decision.name} is refused: ${decision.refused.reason}`, refused: decision.refused, ...base };
  return { on: true, ...(toggle === "default" ? { byDefault: true } : {}), ...base, ...(decision.target ? { decision: decision.target } : {}) };
}

/** The decision model's digest, and the measured entry per group it matches (none when the digest can't be read). */
export type UseCheckDigestState = { digest?: string; error?: string; passed: Partial<Record<UseCheckGroup, MeasuredDigest>> };

/** Reads the decision model's digest (the shared reader) and matches it against the shared measured table. */
export async function useCheckDigestState(target: Pick<DecisionModelTarget, "baseUrl" | "model">, options: { timeoutMs?: number; fetchImpl?: typeof fetch; table?: readonly MeasuredDigest[] } = {}): Promise<UseCheckDigestState> {
  const reading = await readModelDigest(target, options);
  if (!reading.ok) return { error: reading.reason, passed: {} };
  // The shared reader marks a remote entry and leaves refusing it to its caller: the use check runs on a local model only.
  if (reading.remote) return { error: "Ollama serves the model remotely", passed: {} };
  const live = useCheckLive();
  const table = options.table ?? MEASURED_DIGESTS;
  const passed: UseCheckDigestState["passed"] = {};
  for (const group of ["recall", "search"] as const) {
    const entry = useCheckDigestPassed(reading.digest, group, live, table);
    if (entry) passed[group] = entry;
  }
  return { digest: reading.digest, passed };
}

/** Whether a turn's job runs the check, and how; or why not. */
export type UseCheckRun =
  | { run: true; byDefault: boolean; digest?: string; search: boolean }
  | { run: false; why: "off" | "no_measured_digest" | "digest_unreadable" | "digest_not_measured" };

/** Whether the job needs the digest at all: on by hand (for the record), or on by default with something measured. */
export function useCheckNeedsDigest(settings: ExperientialWeightingSettings, table: readonly MeasuredDigest[] = MEASURED_DIGESTS): boolean {
  return settings.on && (!settings.byDefault || useCheckMeasurements(table).length > 0);
}

/**
 * The run decision, pure: from the settings (experientialWeightingSettings), the digest reading (ollamaModelDigest, or
 * undefined when not read) and the measured table. Off: not run. On by hand: run, every candidate asked, whatever the
 * digest. On by default: run only when the digest is listed for recall hits (useCheckDigestPassed, with the live
 * Definition, bands and echo threshold); search hits only when it is listed for them too. Nothing measured, a digest
 * that can't be read, or one not listed: not run.
 */
export function useCheckRunFor(settings: ExperientialWeightingSettings, reading: OllamaDigestReading | undefined, table: readonly MeasuredDigest[] = MEASURED_DIGESTS, live = useCheckLive()): UseCheckRun {
  if (!settings.on || !settings.decision) return { run: false, why: "off" };
  // A remote entry's digest isn't the weights the decisions run on here: it reads as unreadable.
  const digest = reading?.ok && !reading.remote ? reading.digest : undefined;
  if (!settings.byDefault) return { run: true, byDefault: false, ...(digest ? { digest } : {}), search: true };
  if (useCheckMeasurements(table).length === 0) return { run: false, why: "no_measured_digest" };
  if (!digest) return { run: false, why: "digest_unreadable" };
  if (!useCheckDigestPassed(digest, "recall", live, table)) return { run: false, why: "digest_not_measured" };
  return { run: true, byDefault: true, digest, search: Boolean(useCheckDigestPassed(digest, "search", live, table)) };
}

/**
 * For doctor: the use check's decision model, its digest and, per group, the shared table's status for it
 * (measuredDigestStatus: measured, unsupported, not measured, unreadable), which doctor words with measuredDigestStatusText.
 */
export type UseCheckDoctorReading = { model: string; digest?: string; error?: string; passed: UseCheckGroup[]; status: Record<UseCheckGroup, MeasuredDigestStatus> };

/** The live values a measured entry for the use check is matched against (the shared matcher's `live`). */
export function useCheckMatchLive(live = useCheckLive()): MeasuredDigestLive {
  return { feature: USE_CHECK_FEATURE, hash: live.hash, parameters: useCheckParameters(live) };
}

/** Doctor's reading (`mindstone doctor` and GET /admin/doctor): undefined when the check can't run at all (off, no or a refused model). */
export async function useCheckDoctorReading(config: MindStoneConfig | undefined, paths?: MindStoneRuntimePaths, options: { timeoutMs?: number; fetchImpl?: typeof fetch } = {}): Promise<UseCheckDoctorReading | undefined> {
  const settings = experientialWeightingSettings(config, paths);
  if (!settings.on || !settings.decision) return undefined;
  let reading: OllamaDigestReading;
  try {
    reading = await readModelDigest(settings.decision, options);
  } catch (error) {
    reading = { ok: false, reason: error instanceof Error ? error.message : String(error) };
  }
  const match = useCheckMatchLive();
  const status = { recall: measuredDigestStatus(reading, "recall", match), search: measuredDigestStatus(reading, "search", match) };
  const passed = (["recall", "search"] as const).filter((group) => status[group].state === "measured");
  const error = !reading.ok ? reading.reason : reading.remote ? "Ollama serves the model remotely" : undefined;
  return { model: settings.decision.name, ...(reading.ok ? { digest: reading.digest } : {}), ...(error ? { error } : {}), passed, status };
}

/** The reply as the model reads it: masked first, then cut (head and tail with a marker between). */
export function weightingReplyBounded(text: string): string {
  const masked = redactSecrets(text.trim());
  if (masked.length <= WEIGHTING_REPLY_MAX_CHARS) return masked;
  return `${masked.slice(0, WEIGHTING_REPLY_HEAD_CHARS)}\n[... cut ...]\n${masked.slice(masked.length - WEIGHTING_REPLY_TAIL_CHARS)}`;
}

/** One memory's state: the owner's typed words, that memory with its label, and the reply; each masked and bounded. */
export function experientialWeightingState(ownerMessage: string, memoryText: string, label: string | undefined, reply: string): { owner_message: string; memory: string; reply: string } {
  return { owner_message: recallCheckBounded(ownerMessage), memory: recallCandidateMemoryText(memoryText, label), reply: weightingReplyBounded(reply) };
}

/** used: a certain yes to both used and depended. Anything else is no change, with the reason. */
export type WeightingAnswer = "used" | "not_used" | "not_depended" | "uncertain" | "error";

/**
 * How one memory's answers read: `used` only when BOTH `used` and `depended` are a certain yes. A certain no to used
 * is not_used, else a certain no to depended is not_depended, else uncertain. A missing or malformed answer is error.
 * Every outcome but `used` changes nothing.
 */
export function readWeightingAnswers(run: Pick<DecisionRun, "answers">): WeightingAnswer {
  const used = run.answers.used;
  const depended = run.answers.depended;
  if (!used || !depended || used.type !== "noul" || depended.type !== "noul" || typeof used.value !== "boolean" || typeof depended.value !== "boolean") return "error";
  if (used.certain && used.value === true && depended.certain && depended.value === true) return "used";
  if (used.certain && used.value === false) return "not_used";
  if (depended.certain && depended.value === false) return "not_depended";
  return "uncertain";
}

/** A reading with the echo check: `echo` is a `used` reading whose memory the owner's typed words already hold. */
export type WeightingReading = WeightingAnswer | "echo";

/**
 * Whether the owner's typed words already hold what the reply took from the memory: the words the reply shares with
 * the memory's text (not its label), held by the owner's text at the echo threshold (textHolds).
 */
export function weightingEcho(texts: { ownerMessage: string; memoryText: string; reply: string }, threshold: number = USE_CHECK_ECHO_THRESHOLD): boolean {
  return textHolds({ holder: texts.ownerMessage, text: texts.memoryText, within: texts.reply, threshold }).held;
}

/**
 * One memory's reading, the echo check applied: `used` from readWeightingAnswers becomes `echo` (no change) when the
 * owner's typed words already hold it. Every other reading is as readWeightingAnswers gives it. The gateway and
 * scripts/probe-decision.mjs both read with this.
 */
export function readWeightingOutcome(run: Pick<DecisionRun, "answers">, texts: { ownerMessage: string; memoryText: string; reply: string }, threshold: number = USE_CHECK_ECHO_THRESHOLD): WeightingReading {
  const reading = readWeightingAnswers(run);
  if (reading !== "used") return reading;
  return weightingEcho(texts, threshold) ? "echo" : "used";
}

/** Whether the owner's message certainly contradicts or replaces the memory (recorded only). */
export function readWeightingContradicted(run: Pick<DecisionRun, "answers">): boolean {
  const c = run.answers.contradicted;
  return Boolean(c && c.type === "noul" && c.certain && c.value === true);
}

/** The answers as recorded: labels and probabilities, never text. */
export function weightingAnswerLabels(run: Pick<DecisionRun, "answers">): Record<string, { value: boolean; probability: number; certain: boolean }> {
  const out: Record<string, { value: boolean; probability: number; certain: boolean }> = {};
  for (const id of ["used", "depended", "contradicted"]) {
    const a = run.answers[id];
    if (a && a.type === "noul" && typeof a.value === "boolean") out[id] = { value: a.value, probability: Math.round(a.probability * 1000) / 1000, certain: a.certain };
  }
  return out;
}

/** Where the agent saw a memory this turn: auto-recall injected it, its memory search showed it, or it read it. */
export type WeightingVia = "recall" | "search" | "read";
/** One memory to ask about: `text` is what the agent was shown (a search hit's snippet, a read's document). */
export type WeightingCandidate = { key: string; text: string; label?: string; via?: WeightingVia };
export type WeightingOutcome = WeightingReading | "invalid" | "refused";
export type WeightingDecide = (input: { state: Record<string, unknown> }) => Promise<Pick<DecisionRun, "answers" | "requests">>;

/**
 * Asks each memory on its own request, one at a time, in order. Never throws: a failure is that memory's `error`
 * (no change); a request over the protocol's limits is `invalid` (not sent); `isRefusal` names errors that are a
 * refusal (data classification), recorded as `refused` (no change).
 */
export async function weighInjectedMemories(input: {
  ownerMessage: string;
  reply: string;
  candidates: ReadonlyArray<WeightingCandidate>;
  decide: WeightingDecide;
  model: string;
  isRefusal?: (error: unknown) => boolean;
  /** The echo threshold (default USE_CHECK_ECHO_THRESHOLD). */
  echoThreshold?: number;
}): Promise<Array<{ key: string; outcome: WeightingOutcome; answers?: ReturnType<typeof weightingAnswerLabels>; contradicted?: boolean; requests: number }>> {
  const out: Array<{ key: string; outcome: WeightingOutcome; answers?: ReturnType<typeof weightingAnswerLabels>; contradicted?: boolean; requests: number }> = [];
  for (const candidate of input.candidates.slice(0, WEIGHTING_MAX_MEMORIES)) {
    const state = experientialWeightingState(input.ownerMessage, candidate.text, candidate.label, input.reply);
    if (decisionRunProblem(EXPERIENTIAL_WEIGHTING_DEFINITION, state, input.model)) {
      out.push({ key: candidate.key, outcome: "invalid", requests: 0 });
      continue;
    }
    try {
      const run = await input.decide({ state });
      const outcome = readWeightingOutcome(run, { ownerMessage: input.ownerMessage, memoryText: candidate.text, reply: input.reply }, input.echoThreshold);
      out.push({ key: candidate.key, outcome, answers: weightingAnswerLabels(run), contradicted: readWeightingContradicted(run), requests: run.requests });
    } catch (error) {
      out.push({ key: candidate.key, outcome: input.isRefusal?.(error) ? "refused" : "error", requests: 0 });
    }
  }
  return out;
}

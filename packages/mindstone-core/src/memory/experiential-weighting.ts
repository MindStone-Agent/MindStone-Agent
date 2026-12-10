/**
 * The automatic use check (#199 part 1, opt-in): after an owner's reply, the decision model is asked of each memory
 * auto-recall put in that turn's prompt whether the reply used it and depended on it. Only a certain yes to both
 * counts as a use (hits +1 and last_applied = now, under the shared use cap: experiential-weights.ts); anything else
 * changes nothing. It never decrements.
 *
 * - One request per memory (the Definition's questions share one group): the state is the owner's own typed words,
 *   that memory with its label, and the reply (the question is about the reply). Never another memory.
 * - `contradicted` (does the owner's message contradict or replace this memory?) is asked in the same request and
 *   recorded on the turn's event only: it changes no weight (a flag for later review).
 * - Off by default: `memory.experientialWeighting.enabled` true (the advanced-settings permission) and a decision
 *   model. Unmeasured until the labelled set (scripts/probe-sets/experiential-weighting.json) passes with 0 false
 *   uses on the decision model it would run with.
 */
import type { MindStoneConfig } from "../config/index.js";
import type { MindStoneRuntimePaths } from "../paths/runtime.js";
import { defineDecision, type DecisionDefinition } from "../decision/definition.js";
import type { DecisionModelTarget } from "../decision/model.js";
import { decisionRunProblem, type DecisionRun } from "../decision/runner.js";
import { decisionModelSettings } from "./learning.js";
import { recallCandidateMemoryText, recallCheckBounded } from "./recall-check.js";
import { redactSecrets } from "./redact.js";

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
      abstainBelow: 0.8,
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

export function experientialWeightingOn(config: MindStoneConfig | undefined): boolean {
  return config?.memory?.experientialWeighting?.enabled === true;
}
export const EXPERIENTIAL_WEIGHTING_OFF_REASON = "the automatic use check is off (opt-in; unmeasured): memory.experientialWeighting.enabled is not true";

export type ExperientialWeightingSettings = { on: boolean; reason?: string; decisionModel?: string; decision?: DecisionModelTarget; refused?: { reason: string; fix: string } };

/** Whether the automatic use check runs: opted into, and a decision model set that passes the checks needing no network. */
export function experientialWeightingSettings(config: MindStoneConfig | undefined, paths?: MindStoneRuntimePaths): ExperientialWeightingSettings {
  const configured = typeof config?.routing?.backgroundDecisionModel === "string" && config.routing.backgroundDecisionModel.trim() ? config.routing.backgroundDecisionModel.trim() : undefined;
  const base = configured ? { decisionModel: configured } : {};
  if (!experientialWeightingOn(config)) return { on: false, reason: EXPERIENTIAL_WEIGHTING_OFF_REASON, ...base };
  const decision = decisionModelSettings(config, paths);
  if (!decision) return { on: false, reason: "no background decision model is set (routing.backgroundDecisionModel)", ...base };
  if (decision.refused) return { on: false, reason: `the decision model ${decision.name} is refused: ${decision.refused.reason}`, refused: decision.refused, ...base };
  return { on: true, ...base, ...(decision.target ? { decision: decision.target } : {}) };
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

export type WeightingCandidate = { key: string; text: string; label?: string };
export type WeightingOutcome = WeightingAnswer | "invalid" | "refused";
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
      out.push({ key: candidate.key, outcome: readWeightingAnswers(run), answers: weightingAnswerLabels(run), contradicted: readWeightingContradicted(run), requests: run.requests });
    } catch (error) {
      out.push({ key: candidate.key, outcome: input.isRefusal?.(error) ? "refused" : "error", requests: 0 });
    }
  }
  return out;
}

/**
 * The recall check (#317 PR C): the decision model asks, for each memory auto-recall is about to put in the
 * prompt, "is this memory relevant to this turn?", and a certain no takes it out.
 *
 * - One request per candidate. The state is that candidate's text and the owner's current message, nothing
 *   else: never another candidate (tev1, given several items in one state, answered every one identically,
 *   #339), never the reply, never other recall. The question set is one yes/no in its own group, so the
 *   Definition's hash is the same for every candidate and a future calibration can be locked to it.
 * - Fail open. Recall is additive, so only a certain no drops a candidate. A yes, an uncertain answer, an error,
 *   a refusal, a request refused locally, a timeout and an unset or refused decision model all keep it, and with
 *   no answer at all the turn gets today's unfiltered recall.
 * - A hard budget. It runs on the reply path before the model call, so every candidate check together gets
 *   RECALL_CHECK_BUDGET_MS; whatever hasn't answered by then is kept, and the turn goes on without waiting.
 * - Off by default: `memory.recallCheck.enabled` true (the advanced-settings permission) and a decision model.
 *   It is unmeasured until the labelled set (scripts/probe-sets/recall-relevance.json) passes on tev1.
 * - The record holds counts, the Definition's hash and "not calibrated": never a memory's text.
 */
import type { MindStoneConfig } from "../config/index.js";
import type { MindStoneRuntimePaths } from "../paths/runtime.js";
import { defineDecision, DECISION_NOT_CALIBRATED, type DecisionDefinition } from "../decision/definition.js";
import type { DecisionModelTarget } from "../decision/model.js";
import { decisionRunProblem, type DecisionRun } from "../decision/runner.js";
import { decisionModelSettings } from "./learning.js";
import { redactSecrets } from "./redact.js";

/**
 * Every candidate check of one turn, together, in milliseconds (warm). Warm requests on tev1 take about 0.2 to
 * 0.4 s (#339 live check), so a full recall of 8 asked one at a time fits; what hasn't answered is kept.
 */
export const RECALL_CHECK_BUDGET_MS = 3_000;
/** How far past the budget a candidate's request may run before the client cuts it off (it is already counted as timed out). */
export const RECALL_CHECK_TIMEOUT_GRACE_MS = 250;
/** At most this many candidate requests in flight at once (Ollama often serves one at a time; the budget holds either way). */
export const RECALL_CHECK_CONCURRENCY = 2;
/** The most of the owner's message, and of each memory, a request carries (masked first). */
export const RECALL_CHECK_TEXT_MAX_CHARS = 2_000;

/** The one question: asked once per candidate, in a request of its own. */
export const RECALL_RELEVANCE_DEFINITION: DecisionDefinition = defineDecision({
  name: "recall_relevance",
  version: 1,
  questions: [
    {
      id: "relevant",
      type: "noul",
      instructions:
        "The owner just sent owner_message to their assistant. memory is one note from the assistant's memory that a search found for it. Would knowing this note help the assistant answer or act on owner_message? A note about the same person, project, place or thing the message is about, or one the answer depends on, is relevant even when it uses other words. A note about something else that only shares a word or a topic is not.",
      criteria: {
        true: "Relevant: the note is about what the message is about, or the answer depends on it.",
        false: "Not relevant: the note is about something else, even if it shares words or a topic with the message.",
      },
      needs: ["owner_message", "memory"],
      group: "candidate",
      // Provisional, not calibrated: a no must reach this to drop a candidate (a yes or anything below keeps it).
      abstainBelow: 0.8,
    },
  ],
});

export function recallCheckOn(config: MindStoneConfig | undefined): boolean {
  return config?.memory?.recallCheck?.enabled === true;
}
export const RECALL_CHECK_OFF_REASON = "the recall check is off (opt-in; unmeasured): memory.recallCheck.enabled is not true";

export type RecallCheckSettings = {
  on: boolean;
  reason?: string;
  decisionModel?: string;
  decision?: DecisionModelTarget;
  refused?: { reason: string; fix: string };
};

/** Whether the recall check runs: opted into, and a decision model set that passes the checks needing no network. */
export function recallCheckSettings(config: MindStoneConfig | undefined, paths?: MindStoneRuntimePaths): RecallCheckSettings {
  const configured = typeof config?.routing?.backgroundDecisionModel === "string" && config.routing.backgroundDecisionModel.trim() ? config.routing.backgroundDecisionModel.trim() : undefined;
  const base = configured ? { decisionModel: configured } : {};
  if (!recallCheckOn(config)) return { on: false, reason: RECALL_CHECK_OFF_REASON, ...base };
  const decision = decisionModelSettings(config, paths);
  if (!decision) return { on: false, reason: "no background decision model is set (routing.backgroundDecisionModel)", ...base };
  if (decision.refused) return { on: false, reason: `the decision model ${decision.name} is refused: ${decision.refused.reason}`, refused: decision.refused, ...base };
  return { on: true, ...base, ...(decision.target ? { decision: decision.target } : {}) };
}

function bounded(text: string): string {
  const masked = redactSecrets(text.trim());
  return masked.length > RECALL_CHECK_TEXT_MAX_CHARS ? `${masked.slice(0, RECALL_CHECK_TEXT_MAX_CHARS)} [cut]` : masked;
}

/** One candidate's state: the owner's message and that memory only, each masked and bounded. */
export function recallRelevanceState(ownerMessage: string, memoryText: string): { owner_message: string; memory: string } {
  return { owner_message: bounded(ownerMessage), memory: bounded(memoryText) };
}

export type RecallCheckAnswer = "relevant" | "not_relevant" | "uncertain" | "error" | "invalid" | "timed_out";

/** One turn's check, as recorded: counts only. */
export type RecallCheckSummary = {
  outcome: "checked" | "not_ready" | "refused" | "failed";
  candidates: number;
  /** Candidates with an answer (relevant, not relevant or uncertain). */
  checked: number;
  dropped: number;
  keptRelevant: number;
  keptUncertain: number;
  timedOut: number;
  errors: number;
  /** Refused locally (over the protocol's limits even cut short): kept, never sent. */
  invalid: number;
  requests: number;
  durationMs: number;
  budgetMs: number;
  definition: { name: string; version: number; hash: string };
  calibrated: false;
  calibration: typeof DECISION_NOT_CALIBRATED;
  model?: string;
  /** Why nothing was asked (not_ready, refused, failed): masked and bounded, never a memory's text. */
  reason?: string;
};

/** What the recall pipeline hands a check, and what it gets back: the candidate keys to drop, and the record. */
export type MemoryRecallCheck = (input: { query: string; candidates: ReadonlyArray<{ key: string; text: string }> }) => Promise<{ drop: ReadonlySet<string>; summary: RecallCheckSummary }>;

/** One candidate's decision (DecisionModelGate.decide under the recall_relevance purpose). Throws on any failure. */
export type RecallCheckDecide = (input: { state: Record<string, unknown>; timeoutMs: number }) => Promise<Pick<DecisionRun, "answers" | "requests">>;

export function emptyRecallCheckSummary(outcome: RecallCheckSummary["outcome"], candidates: number, extra: Partial<RecallCheckSummary> = {}): RecallCheckSummary {
  return {
    outcome,
    candidates,
    checked: 0,
    dropped: 0,
    keptRelevant: 0,
    keptUncertain: 0,
    timedOut: 0,
    errors: 0,
    invalid: 0,
    requests: 0,
    durationMs: 0,
    budgetMs: RECALL_CHECK_BUDGET_MS,
    definition: { name: RECALL_RELEVANCE_DEFINITION.name, version: RECALL_RELEVANCE_DEFINITION.version, hash: RECALL_RELEVANCE_DEFINITION.hash },
    calibrated: false,
    calibration: DECISION_NOT_CALIBRATED,
    ...extra,
  };
}

/** How one answer reads: only a certain no is not relevant; an uncertain answer is kept (fail open). */
export function readRecallRelevance(run: Pick<DecisionRun, "answers">): RecallCheckAnswer {
  const answer = run.answers.relevant;
  if (!answer || answer.type !== "noul" || typeof answer.value !== "boolean") return "error";
  if (!answer.certain) return "uncertain";
  return answer.value ? "relevant" : "not_relevant";
}

/**
 * Checks each candidate on its own request, best first, at most `concurrency` at a time, under one budget for all
 * of them. Never throws: a failed candidate is kept. Resolves by the budget's end whatever is still in flight
 * (what answers after it is ignored).
 */
export async function checkRecallRelevance(input: {
  ownerMessage: string;
  candidates: ReadonlyArray<{ key: string; text: string }>;
  decide: RecallCheckDecide;
  model: string;
  budgetMs?: number;
  concurrency?: number;
  now?: () => number;
}): Promise<{ drop: Set<string>; summary: RecallCheckSummary; answers: RecallCheckAnswer[] }> {
  const now = input.now ?? Date.now;
  const budgetMs = input.budgetMs ?? RECALL_CHECK_BUDGET_MS;
  const started = now();
  const deadline = started + budgetMs;
  const answers: Array<RecallCheckAnswer | undefined> = input.candidates.map(() => undefined);
  let requests = 0;
  let next = 0;
  let closed = false;
  const worker = async (): Promise<void> => {
    while (!closed && next < input.candidates.length && now() < deadline) {
      const index = next;
      next += 1;
      const state = recallRelevanceState(input.ownerMessage, input.candidates[index]!.text);
      if (decisionRunProblem(RECALL_RELEVANCE_DEFINITION, state, input.model)) {
        answers[index] = "invalid";
        continue;
      }
      try {
        // A little past the budget, so a request still running when the budget ends counts as timed out (the race
        // below), not as an error; it is cut off just after.
        const run = await input.decide({ state, timeoutMs: Math.max(1, deadline - now()) + RECALL_CHECK_TIMEOUT_GRACE_MS });
        if (closed) return;
        requests += run.requests;
        answers[index] = readRecallRelevance(run);
      } catch {
        if (closed) return;
        answers[index] = "error";
      }
    }
  };
  const workers = Array.from({ length: Math.max(1, Math.min(input.concurrency ?? RECALL_CHECK_CONCURRENCY, input.candidates.length)) }, () => worker());
  let timer: NodeJS.Timeout | undefined;
  await Promise.race([
    Promise.all(workers),
    new Promise<void>((resolve) => {
      timer = setTimeout(resolve, Math.max(0, deadline - now()));
    }),
  ]);
  if (timer) clearTimeout(timer);
  closed = true;
  // What hadn't answered by now (asked or not yet asked) is kept: timed out.
  const final: RecallCheckAnswer[] = answers.map((answer) => answer ?? "timed_out");
  const drop = new Set<string>();
  final.forEach((answer, index) => {
    if (answer === "not_relevant") drop.add(input.candidates[index]!.key);
  });
  const count = (value: RecallCheckAnswer) => final.filter((answer) => answer === value).length;
  const summary = emptyRecallCheckSummary("checked", input.candidates.length, {
    checked: count("relevant") + count("not_relevant") + count("uncertain"),
    dropped: drop.size,
    keptRelevant: count("relevant"),
    keptUncertain: count("uncertain"),
    timedOut: count("timed_out"),
    errors: count("error"),
    invalid: count("invalid"),
    requests,
    durationMs: now() - started,
    budgetMs,
    model: input.model,
  });
  return { drop, summary, answers: final };
}

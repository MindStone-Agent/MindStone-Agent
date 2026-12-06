/**
 * The recall check (#317 PR C): the decision model asks, for each memory auto-recall is about to put in the
 * prompt, "is this memory relevant to this turn?", and a certain no takes it out.
 *
 * - One request per candidate. The state is that candidate (a short label saying where it comes from, then its
 *   text) and the owner's own typed words in the current message, nothing else: never another candidate (tev1,
 *   given several items in one state, answered every one identically, #339), never the reply, never other
 *   recall, never an attached file's text or a quoted excerpt (the gateway takes those out). The question set is
 *   one yes/no in its own group, so the Definition's hash is the same for every candidate and a future
 *   calibration can be locked to it.
 * - Fail open. Recall is additive, so only a certain no drops a candidate. A yes, an uncertain answer, an error,
 *   a refusal, a request refused locally, a timeout and an unset or refused decision model all keep it, and with
 *   no answer at all the turn gets today's unfiltered recall. A memory marked critical or invariant is never
 *   asked about and never dropped. And a floor: when every answered candidate is a certain no, nothing is dropped
 *   (`all_no_kept`), so a model biased to no, or text steering it, can't empty recall.
 * - A hard budget. It runs on the reply path before the model call, so every candidate check together gets
 *   RECALL_CHECK_BUDGET_MS from one absolute deadline; whatever hasn't answered by then is kept, no request starts
 *   after it, and the turn goes on without waiting.
 * - Off by default: `memory.recallCheck.enabled` true (the advanced-settings permission) and a decision model.
 *   It is unmeasured until the labelled set (scripts/probe-sets/recall-relevance.json) and the end-to-end measure
 *   on a real store pass on tev1, and it needs a circuit breaker for an always-slow model before it can default on.
 * - The record holds counts, ids, the Definition's hash and "not calibrated": never a memory's text.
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
 * 0.4 s (#339 live check), so a full recall of 8 asked two at a time fits; what hasn't answered is kept.
 */
export const RECALL_CHECK_BUDGET_MS = 3_000;
/** How far past the budget a candidate's request may run before the client cuts it off (it is already counted as timed out). */
export const RECALL_CHECK_TIMEOUT_GRACE_MS = 250;
/** At most this many candidate requests in flight at once (Ollama often serves one at a time; the budget holds either way). */
export const RECALL_CHECK_CONCURRENCY = 2;
/** The most of the owner's message, and of each memory, a request carries (masked first). */
export const RECALL_CHECK_TEXT_MAX_CHARS = 2_000;
/** Over the limit, the text keeps its head and its tail (the end of a long chunk often holds the point). */
export const RECALL_CHECK_HEAD_CHARS = 1_400;
export const RECALL_CHECK_TAIL_CHARS = 500;
export const RECALL_CHECK_CUT_MARKER = "\n[... cut ...]\n";
/** The most of a candidate's label (its title, description or source) a request carries. */
export const RECALL_CHECK_LABEL_MAX_CHARS = 200;

/** What every framing tells the model about its two inputs. */
const RECALL_STATE_PREAMBLE =
  "The owner just typed owner_message to their assistant. memory is one note from the assistant's memory that a search found for it: its first line, when it has one before a blank line, says what the note is or where it comes from, and the rest is the note (perhaps a part of a longer one).";

/** The "useful" wording (#317 PR C live probe: "direct" dropped next steps and constraints the question needs). */
const USEFUL_INSTRUCTIONS =
  "Could this memory help answer the owner's message or make the reply more useful or personal, even indirectly (a next step, a constraint, a related detail)? Say no only when it has nothing to do with what the owner is asking about.";
const USEFUL_CRITERIA = {
  true: "Yes: it could help, directly or indirectly (a next step, a constraint, a related detail).",
  false: "No: it has nothing to do with what the owner is asking about.",
};

/**
 * The framings of the question (`memory.recallCheck.framing`), each its own Definition with its own name, version and
 * hash. Every question is asked in the per-candidate group, so a candidate is always one request whatever the
 * framing. "useful" is the default (the safest measured); none has passed the probe set's zero-miss line on tev1.
 */
export const RECALL_CHECK_FRAMINGS = ["direct", "useful", "two_question"] as const;
export type RecallCheckFraming = (typeof RECALL_CHECK_FRAMINGS)[number];
/**
 * The default framing: "useful", the safest measured on both models (2c52655: 1 of 88 relevant memories wrongly
 * dropped on tev1 and on nimble, against 4 of 88 for "direct"). The check itself stays opt-in and off.
 */
export const RECALL_CHECK_DEFAULT_FRAMING: RecallCheckFraming = "useful";

/** direct (the first framing; dropped implied-relevant memories live): is the note about what the message is about. */
export const RECALL_RELEVANCE_DEFINITION: DecisionDefinition = defineDecision({
  name: "recall_relevance",
  version: 2,
  questions: [
    {
      id: "relevant",
      type: "noul",
      instructions:
        `${RECALL_STATE_PREAMBLE} Would knowing this note help the assistant answer or act on owner_message? A note about the same person, project, place or thing the message is about, or one the answer depends on, is relevant even when it uses other words. A note about something else that only shares a word or a topic is not.`,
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

/** useful: could the note help the reply at all, even indirectly. */
export const RECALL_RELEVANCE_USEFUL_DEFINITION: DecisionDefinition = defineDecision({
  name: "recall_relevance_useful",
  version: 1,
  questions: [
    { id: "useful", type: "noul", instructions: `${RECALL_STATE_PREAMBLE} ${USEFUL_INSTRUCTIONS}`, criteria: USEFUL_CRITERIA, needs: ["owner_message", "memory"], group: "candidate", abstainBelow: 0.8 },
  ],
});

/** two_question: the direct question and the useful one, together in the candidate's one request; dropped only when both are a certain no. */
export const RECALL_RELEVANCE_TWO_QUESTION_DEFINITION: DecisionDefinition = defineDecision({
  name: "recall_relevance_two_question",
  version: 1,
  questions: [
    {
      id: "direct",
      type: "noul",
      instructions: `${RECALL_STATE_PREAMBLE} Is this memory about what the owner's message asks?`,
      criteria: { true: "Yes: the note is about what the message asks.", false: "No: the note is about something else." },
      needs: ["owner_message", "memory"],
      group: "candidate",
      abstainBelow: 0.8,
    },
    { id: "useful", type: "noul", instructions: `${RECALL_STATE_PREAMBLE} ${USEFUL_INSTRUCTIONS}`, criteria: USEFUL_CRITERIA, needs: ["owner_message", "memory"], group: "candidate", abstainBelow: 0.8 },
  ],
});

export const RECALL_RELEVANCE_DEFINITIONS: Readonly<Record<RecallCheckFraming, DecisionDefinition>> = Object.freeze({
  direct: RECALL_RELEVANCE_DEFINITION,
  useful: RECALL_RELEVANCE_USEFUL_DEFINITION,
  two_question: RECALL_RELEVANCE_TWO_QUESTION_DEFINITION,
});

/** The configured framing; anything unknown is the default. */
export function recallCheckFraming(config: MindStoneConfig | undefined): RecallCheckFraming {
  const value = config?.memory?.recallCheck?.framing;
  return (RECALL_CHECK_FRAMINGS as readonly string[]).includes(value as string) ? (value as RecallCheckFraming) : RECALL_CHECK_DEFAULT_FRAMING;
}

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

/** Masked first (so a secret across the cut is masked whole), then cut: over the limit, its head and tail with a marker between. */
export function recallCheckBounded(text: string): string {
  const masked = redactSecrets(text.trim());
  if (masked.length <= RECALL_CHECK_TEXT_MAX_CHARS) return masked;
  return `${masked.slice(0, RECALL_CHECK_HEAD_CHARS)}${RECALL_CHECK_CUT_MARKER}${masked.slice(masked.length - RECALL_CHECK_TAIL_CHARS)}`;
}

/** A candidate as the model reads it: its label (one line, masked, bounded), a blank line, then its text. */
export function recallCandidateMemoryText(text: string, label?: string): string {
  const body = recallCheckBounded(text);
  const line = label ? redactSecrets(label.replace(/\s+/g, " ").trim()).slice(0, RECALL_CHECK_LABEL_MAX_CHARS) : "";
  return line ? `${line}\n\n${body}` : body;
}

/** One candidate's state: the owner's typed words and that memory only, each masked and bounded. */
export function recallRelevanceState(ownerMessage: string, memoryText: string, label?: string): { owner_message: string; memory: string } {
  return { owner_message: recallCheckBounded(ownerMessage), memory: recallCandidateMemoryText(memoryText, label) };
}

const truthy = (value: unknown): boolean => value === true || (typeof value === "string" && value.trim().toLowerCase() === "true");

/**
 * A memory marked critical, or carrying an invariant (the rule's text, a non-empty string; `true` is read the same):
 * never asked about, never dropped.
 */
export function recallCheckProtected(metadata: Record<string, unknown> | undefined): boolean {
  const invariant = metadata?.invariant;
  const hasInvariant = invariant === true || (typeof invariant === "string" && invariant.trim() !== "" && invariant.trim().toLowerCase() !== "false");
  return truthy(metadata?.critical) || hasInvariant;
}

/**
 * A candidate's label: for a transcript chunk a short source line (never its session key), otherwise its title or
 * name and its description when that says more.
 */
export function recallCandidateLabel(hit: { kind: string; title?: string; timestamp?: string; metadata?: Record<string, unknown> }): string | undefined {
  const meta = hit.metadata ?? {};
  if (hit.kind === "transcript") {
    const role = meta.role === "assistant" ? "the assistant's reply" : meta.role === "user" ? "the owner's message" : "an entry";
    const day = typeof hit.timestamp === "string" ? hit.timestamp.slice(0, 10) : "";
    return `From an earlier conversation: ${role}${day ? `, ${day}` : ""}`;
  }
  const title = [meta.name, hit.title].find((v): v is string => typeof v === "string" && v.trim() !== "")?.trim();
  const description = typeof meta.description === "string" && meta.description.trim() ? meta.description.trim() : undefined;
  if (title && description && description !== title && !description.startsWith(title)) return `${title}: ${description}`;
  return title ?? description;
}

export type RecallCheckAnswer = "relevant" | "not_relevant" | "uncertain" | "error" | "invalid" | "timed_out" | "protected";

/** One turn's check, as recorded: counts and ids only. */
export type RecallCheckSummary = {
  /**
   * checked: asked, and the certain no's dropped. all_no_kept: every answered candidate was a certain no, so nothing
   * was dropped (the floor). skipped: nothing asked (no typed words in the message, or a file block that can't be
   * told apart). not_ready, refused, failed: nothing asked, see reason.
   */
  outcome: "checked" | "all_no_kept" | "skipped" | "not_ready" | "refused" | "failed";
  candidates: number;
  /** Candidates with an answer (relevant, not relevant or uncertain). */
  checked: number;
  dropped: number;
  keptRelevant: number;
  keptUncertain: number;
  /** Marked critical or invariant: not asked, kept. */
  keptProtected: number;
  /** Certain no's kept by the floor (all_no_kept). */
  keptByFloor: number;
  timedOut: number;
  errors: number;
  /** Refused locally (over the protocol's limits even cut short): kept, never sent. */
  invalid: number;
  /** HTTP requests sent before the budget ended (retries counted), whether or not they answered in time. */
  requests: number;
  durationMs: number;
  budgetMs: number;
  definition: { name: string; version: number; hash: string };
  calibrated: false;
  calibration: typeof DECISION_NOT_CALIBRATED;
  model?: string;
  /** The dropped memories' ids (never their text), so a turn whose every memory was dropped is still on record. */
  droppedIds?: Array<{ id: string; chunkId: string }>;
  /** Why nothing was asked (skipped, not_ready, refused, failed): masked and bounded, never a memory's text. */
  reason?: string;
};

export type RecallCheckCandidate = { key: string; text: string; label?: string; protected?: boolean };

/** What the recall pipeline hands a check, and what it gets back: the candidate keys to drop, and the record. */
export type MemoryRecallCheck = (input: { query: string; candidates: ReadonlyArray<RecallCheckCandidate> }) => Promise<{ drop: ReadonlySet<string>; summary: RecallCheckSummary }>;

/**
 * One candidate's decision (DecisionModelGate.decide under the recall_relevance purpose). Both times are absolute (ms
 * since the epoch): no request (or retry) may start after `startBy` (the budget's end), and a request still running is
 * cut off at `deadline` (a little later). `onSend` is called as each request is sent. Throws on any failure.
 */
export type RecallCheckDecide = (input: { state: Record<string, unknown>; startBy: number; deadline: number; onSend: () => void }) => Promise<Pick<DecisionRun, "answers" | "requests">>;

export function emptyRecallCheckSummary(outcome: RecallCheckSummary["outcome"], candidates: number, extra: Partial<RecallCheckSummary> = {}, definition: DecisionDefinition = RECALL_RELEVANCE_DEFINITIONS[RECALL_CHECK_DEFAULT_FRAMING]): RecallCheckSummary {
  return {
    outcome,
    candidates,
    checked: 0,
    dropped: 0,
    keptRelevant: 0,
    keptUncertain: 0,
    keptProtected: 0,
    keptByFloor: 0,
    timedOut: 0,
    errors: 0,
    invalid: 0,
    requests: 0,
    durationMs: 0,
    budgetMs: RECALL_CHECK_BUDGET_MS,
    definition: { name: definition.name, version: definition.version, hash: definition.hash },
    calibrated: false,
    calibration: DECISION_NOT_CALIBRATED,
    ...extra,
  };
}

/**
 * How one candidate's answers read, for any framing: not relevant only when EVERY question of the Definition is a
 * certain no (two_question: both); relevant when any is a certain yes; otherwise uncertain, which keeps it (fail
 * open). A missing or malformed answer is an error, which keeps it too.
 */
export function readRecallRelevance(run: Pick<DecisionRun, "answers">, definition: DecisionDefinition = RECALL_RELEVANCE_DEFINITIONS[RECALL_CHECK_DEFAULT_FRAMING]): RecallCheckAnswer {
  const answers = definition.questions.map((q) => run.answers[q.id]);
  if (answers.some((a) => !a || a.type !== "noul" || typeof a.value !== "boolean")) return "error";
  if (answers.every((a) => a!.certain && a!.value === false)) return "not_relevant";
  if (answers.some((a) => a!.certain && a!.value === true)) return "relevant";
  return "uncertain";
}

/**
 * Which candidates a set of answers drops: the certain no's, except that a protected candidate is never dropped, and
 * when every answered candidate is a certain no nothing is (the floor).
 */
export function recallCheckDrops(answers: ReadonlyArray<RecallCheckAnswer>): { drop: number[]; floor: boolean } {
  const answered = answers.filter((a) => a === "relevant" || a === "not_relevant" || a === "uncertain");
  const no = answers.flatMap((a, i) => (a === "not_relevant" ? [i] : []));
  if (answered.length > 0 && no.length === answered.length) return { drop: [], floor: true };
  return { drop: no, floor: false };
}

/**
 * Checks each candidate on its own request, best first, at most `concurrency` at a time, under one absolute deadline
 * for all of them. Never throws: a failed candidate is kept. Resolves by the deadline whatever is still in flight
 * (what answers after it is ignored).
 */
export async function checkRecallRelevance(input: {
  ownerMessage: string;
  candidates: ReadonlyArray<RecallCheckCandidate>;
  decide: RecallCheckDecide;
  model: string;
  /** The framing's Definition (RECALL_RELEVANCE_DEFINITIONS); the default framing (useful) when absent. */
  definition?: DecisionDefinition;
  budgetMs?: number;
  concurrency?: number;
  now?: () => number;
}): Promise<{ drop: Set<string>; summary: RecallCheckSummary; answers: RecallCheckAnswer[] }> {
  const now = input.now ?? Date.now;
  const definition = input.definition ?? RECALL_RELEVANCE_DEFINITIONS[RECALL_CHECK_DEFAULT_FRAMING];
  const budgetMs = input.budgetMs ?? RECALL_CHECK_BUDGET_MS;
  const started = now();
  const deadline = started + budgetMs;
  const answers: Array<RecallCheckAnswer | undefined> = input.candidates.map((c) => (c.protected ? "protected" : undefined));
  const queue = input.candidates.flatMap((c, i) => (c.protected ? [] : [i]));
  let requests = 0;
  let next = 0;
  let closed = false;
  const worker = async (): Promise<void> => {
    while (!closed && next < queue.length && now() < deadline) {
      const index = queue[next]!;
      next += 1;
      const candidate = input.candidates[index]!;
      const state = recallRelevanceState(input.ownerMessage, candidate.text, candidate.label);
      if (decisionRunProblem(definition, state, input.model)) {
        answers[index] = "invalid";
        continue;
      }
      try {
        // Nothing starts after the budget; a request still running when it ends counts as timed out (the race below),
        // not as an error, and the client cuts it off a little later.
        const run = await input.decide({ state, startBy: deadline, deadline: deadline + RECALL_CHECK_TIMEOUT_GRACE_MS, onSend: () => { if (!closed) requests += 1; } });
        if (closed) return;
        answers[index] = readRecallRelevance(run, definition);
      } catch {
        if (closed) return;
        answers[index] = "error";
      }
    }
  };
  const width = Math.max(1, Math.min(input.concurrency ?? RECALL_CHECK_CONCURRENCY, queue.length));
  const workers = Array.from({ length: width }, () => worker());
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
  const { drop: dropIndexes, floor } = recallCheckDrops(final);
  const drop = new Set(dropIndexes.map((i) => input.candidates[i]!.key));
  const count = (value: RecallCheckAnswer) => final.filter((answer) => answer === value).length;
  const summary = emptyRecallCheckSummary(floor ? "all_no_kept" : "checked", input.candidates.length, {
    checked: count("relevant") + count("not_relevant") + count("uncertain"),
    dropped: drop.size,
    keptRelevant: count("relevant"),
    keptUncertain: count("uncertain"),
    keptProtected: count("protected"),
    keptByFloor: floor ? count("not_relevant") : 0,
    timedOut: count("timed_out"),
    errors: count("error"),
    invalid: count("invalid"),
    requests,
    durationMs: now() - started,
    budgetMs,
    model: input.model,
  }, definition);
  return { drop, summary, answers: final };
}

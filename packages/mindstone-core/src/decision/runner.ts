/**
 * Running a Definition against a decision model (#317 phase 2, decision models).
 *
 * Wire-compatible with the Arbiter engine's /v1/systemone protocol as of arbiter commit 2df5e65; independent implementation.
 * MindStone-Agent ships its own Definition runner.
 *
 * - Composition: one shared request for the questions with no group that are not `isolated`, then one request
 *   per group (its questions together, in first-appearance order), then one request per isolated
 *   question, each in the Definition's order. Each request carries only the state keys its questions need.
 * - Reading answers: a yes/no is true at p >= 0.5, with probability max(p, 1 - p); a choice is its most
 *   probable option, a tie going to the option listed first; a score is its most probable level (a tie to the
 *   lower level), never the rounded mean.
 * - The abstain rule: an answer below its question's band is `certain: false` ("uncertain"); callers treat an
 *   uncertain answer as no change. The bands are provisional: every run is `calibrated: false`.
 * - A missing or malformed answer for any question asked fails the whole run (a backend error): nothing is
 *   decided from part of an answer.
 */
import { DecisionError, postSystemOne, systemOneRequestProblem, type SystemOneAttempt, type SystemOneRequestBody, type SystemOneWireQuestion } from "./client.js";
import { decisionQuestionProblem, type DecisionDefinition, type DecisionQuestion } from "./definition.js";

export type DecisionAnswer = {
  type: DecisionQuestion["type"];
  /** noul: the yes/no; choice: the option; score: the level. */
  value: boolean | string | number;
  /** How likely the value is, by the model's own probabilities. */
  probability: number;
  /** probability >= the question's band. */
  certain: boolean;
  /** score: the model's mean level, kept for the record (never used as the level). */
  mean?: number;
  /** The server's optional `confidence`, kept for the record. */
  confidence?: number;
};

export type DecisionRun = {
  definition: { name: string; version: number; hash: string };
  answers: Record<string, DecisionAnswer>;
  /** True when every answer is certain. */
  allCertain: boolean;
  calibrated: false;
  /** HTTP requests sent (retries counted). */
  requests: number;
  durationMs: number;
};

export type DecisionRunOptions = {
  definition: DecisionDefinition;
  /** Every input any question needs. A key a question needs and the state lacks is refused locally. */
  state: Record<string, unknown>;
  model: string;
  baseUrl: string;
  timeoutMs: number;
  keepAlive?: string;
  fetchImpl?: typeof fetch;
  now?: () => number;
  sleep?: (ms: number) => Promise<void>;
  onAttempt?: (attempt: SystemOneAttempt) => void;
  /** Called just before each HTTP attempt is sent. */
  onSend?: () => void;
  /** Epoch ms after which no request (or retry) starts. */
  startBy?: number;
};

function wireQuestion(question: DecisionQuestion): SystemOneWireQuestion {
  switch (question.type) {
    case "noul":
      return { type: "noul", instructions: question.instructions, criteria: { true: question.criteria.true, false: question.criteria.false } };
    case "choice":
      // Serialised in definition order (options are never index-like, so the object keeps it).
      return { type: "choice", instructions: question.instructions, criteria: Object.fromEntries(question.criteria.map((o) => [o.option, o.description])) };
    case "score":
      return { type: "score", instructions: question.instructions, criteria: [...question.criteria] };
  }
}

/**
 * The requests a Definition becomes: the shared one first (the ungrouped, non-isolated questions, if any), then
 * one per group in first-appearance order, then each isolated question. Each carries only the state its questions need.
 */
export function decisionRequestGroups(definition: DecisionDefinition): DecisionQuestion[][] {
  const shared = definition.questions.filter((q) => !q.isolated && q.group === undefined);
  const groups = new Map<string, DecisionQuestion[]>();
  for (const q of definition.questions) {
    if (q.isolated || q.group === undefined) continue;
    const list = groups.get(q.group) ?? [];
    list.push(q);
    groups.set(q.group, list);
  }
  const isolated = definition.questions.filter((q) => q.isolated).map((q) => [q]);
  return [...(shared.length ? [shared] : []), ...groups.values(), ...isolated];
}

/** The request body for one group: its questions in order, and only the state keys they need. */
export function decisionRequestBody(group: readonly DecisionQuestion[], state: Record<string, unknown>, model: string, keepAlive?: string): SystemOneRequestBody {
  const needed = [...new Set(group.flatMap((q) => q.needs))];
  const missing = needed.filter((key) => !Object.prototype.hasOwnProperty.call(state, key));
  if (missing.length) throw new DecisionError("invalid_input", `the state lacks ${missing.length} input(s) a question needs`);
  return {
    model,
    state: Object.fromEntries(needed.map((key) => [key, state[key]])),
    questions: Object.fromEntries(group.map((q) => [q.id, wireQuestion(q)])),
    ...(keepAlive ? { keep_alive: keepAlive } : {}),
  };
}

/**
 * Why a run of this Definition on this state can't be sent, or undefined: every request body is built and
 * checked against the local limits (the UTF-8 size of the serialised body included), exactly as runDecision
 * would before sending. Callers shrink their state until this passes.
 */
export function decisionRunProblem(definition: DecisionDefinition, state: Record<string, unknown>, model: string): string | undefined {
  try {
    for (const group of decisionRequestGroups(definition)) {
      const problem = systemOneRequestProblem(decisionRequestBody(group, state, model));
      if (problem) return problem.message;
    }
    return undefined;
  } catch (error) {
    return error instanceof Error ? error.message : String(error);
  }
}

const isProbability = (value: unknown): value is number => typeof value === "number" && Number.isFinite(value) && value >= 0 && value <= 1;

/** One question's answer read from the wire; throws a backend error when it is missing or malformed. */
export function readDecisionAnswer(question: DecisionQuestion, raw: unknown): DecisionAnswer {
  const malformed = () => new DecisionError("backend_error", `the answer to question ${question.id} is missing or malformed`);
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) throw malformed();
  const record = raw as Record<string, unknown>;
  const confidence = typeof record.confidence === "number" && Number.isFinite(record.confidence) ? { confidence: record.confidence } : {};
  if (question.type === "noul") {
    const p = record.noul;
    if (!isProbability(p)) throw malformed();
    const probability = Math.max(p, 1 - p);
    return { type: "noul", value: p >= 0.5, probability, certain: probability >= question.abstainBelow, ...confidence };
  }
  const probabilities = record.probabilities;
  if (!probabilities || typeof probabilities !== "object" || Array.isArray(probabilities)) throw malformed();
  const table = probabilities as Record<string, unknown>;
  const keys = question.type === "choice" ? question.criteria.map((o) => o.option) : question.criteria.map((_, level) => String(level));
  let best = -1;
  let bestP = -1;
  keys.forEach((key, index) => {
    const p = table[key];
    if (p === undefined) return;
    if (!isProbability(p)) throw malformed();
    // Strictly greater: a tie keeps the one listed first (the lower level for a score).
    if (p > bestP) {
      best = index;
      bestP = p;
    }
  });
  if (best < 0) throw malformed();
  const certain = bestP >= question.abstainBelow;
  if (question.type === "choice") return { type: "choice", value: keys[best]!, probability: bestP, certain, ...confidence };
  const mean = typeof record.score === "number" && Number.isFinite(record.score) ? { mean: record.score } : {};
  return { type: "score", value: best, probability: bestP, certain, ...mean, ...confidence };
}

/** Runs a Definition: the shared request, each group and each isolated question, in order, under one deadline. Throws DecisionError. */
export async function runDecision(options: DecisionRunOptions): Promise<DecisionRun> {
  const now = options.now ?? Date.now;
  const started = now();
  const deadline = started + options.timeoutMs;
  for (const question of options.definition.questions) {
    const problem = decisionQuestionProblem(question);
    if (problem) throw new DecisionError("invalid_input", problem);
  }
  const groups = decisionRequestGroups(options.definition);
  // Every body is built (and every limit checked) before the first is sent: nothing goes out for a run that can't finish.
  const bodies = groups.map((group) => decisionRequestBody(group, options.state, options.model, options.keepAlive));
  let requests = 0;
  const answers: Record<string, DecisionAnswer> = {};
  for (const [index, body] of bodies.entries()) {
    const raw = await postSystemOne({
      baseUrl: options.baseUrl,
      body,
      deadline,
      ...(options.fetchImpl ? { fetchImpl: options.fetchImpl } : {}),
      now,
      ...(options.sleep ? { sleep: options.sleep } : {}),
      ...(options.onSend ? { onSend: options.onSend } : {}),
      ...(options.startBy !== undefined ? { startBy: options.startBy } : {}),
      onAttempt: (attempt) => {
        requests += 1;
        options.onAttempt?.(attempt);
      },
    });
    for (const question of groups[index]!) answers[question.id] = readDecisionAnswer(question, raw[question.id]);
  }
  return {
    definition: { name: options.definition.name, version: options.definition.version, hash: options.definition.hash },
    answers,
    allCertain: Object.values(answers).every((answer) => answer.certain),
    calibrated: false,
    requests,
    durationMs: now() - started,
  };
}

/** The answers as the record keeps them: values, probabilities and certainty, never text. */
export function decisionAnswersRecord(run: DecisionRun): Record<string, { value: boolean | string | number; p: number; certain: boolean }> {
  return Object.fromEntries(Object.entries(run.answers).map(([id, a]) => [id, { value: a.value, p: Math.round(a.probability * 1000) / 1000, certain: a.certain }]));
}

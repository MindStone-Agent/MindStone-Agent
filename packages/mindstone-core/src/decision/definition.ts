/**
 * Decision Definitions (#317 phase 2, decision models): typed questions a decision model answers over
 * Ollama's `POST /v1/systemone`.
 *
 * Wire-compatible with the Arbiter engine's /v1/systemone protocol as of arbiter commit 2df5e65; independent implementation.
 * MindStone-Agent ships its own Definition runner.
 *
 * A Definition is a fixed, ordered list of questions. Each question is a yes/no (`noul`), a pick of one
 * option (`choice`) or a level on a scale (`score`), names the state keys it reads (`needs`), and carries a
 * provisional band (`abstainBelow`): an answer whose probability is below it is "uncertain", and an
 * uncertain answer changes nothing. No band here is calibrated: every Definition is `calibrated: false`
 * until a calibration exists, and callers report it as "not calibrated".
 *
 * A model's answers depend on what else is asked in the same request, so a Definition's question set, order,
 * isolation and groups are fixed and hashed (`hash`). A future calibration is locked to that hash.
 */
import { createHash } from "node:crypto";

export const DECISION_MAX_QUESTIONS = 64;
/** tev1 allows 24 options and nimble 26; the lower bound is used for both. */
export const DECISION_MAX_OPTIONS = 24;
export const DECISION_MIN_OPTIONS = 2;
export const DECISION_MAX_LEVELS = 10;
export const DECISION_MIN_LEVELS = 2;
/** What every Definition reports until a calibration exists. */
export const DECISION_NOT_CALIBRATED = "not calibrated";

export type DecisionQuestionType = "noul" | "choice" | "score";

type QuestionBase = {
  /** Letters, digits, `_`, `.` and `-`; unique in its Definition. */
  id: string;
  instructions: string;
  /** The state keys the question reads: only these are sent with it. At least one. */
  needs: readonly string[];
  /** Asked in a request of its own, so no other question in the Definition shapes its answer. */
  isolated?: boolean;
  /**
   * Asked in one request with the other questions of the same group (and only their state keys), apart from the
   * shared request. A model's answers depend on what else is in a request, so questions about one thing (one
   * message) are grouped to keep other things (other messages) out of their state. Not with `isolated`.
   */
  group?: string;
  /** Provisional, uncalibrated band: an answer below it is uncertain. Above 0.5, at most 1. */
  abstainBelow: number;
};

export type DecisionNoulQuestion = QuestionBase & { type: "noul"; criteria: { true: string; false: string } };
export type DecisionChoiceQuestion = QuestionBase & { type: "choice"; criteria: ReadonlyArray<{ option: string; description: string }> };
/** Levels 0 to n-1, in order. */
export type DecisionScoreQuestion = QuestionBase & { type: "score"; criteria: readonly string[] };
export type DecisionQuestion = DecisionNoulQuestion | DecisionChoiceQuestion | DecisionScoreQuestion;

export type DecisionDefinition = {
  readonly name: string;
  readonly version: number;
  readonly questions: readonly DecisionQuestion[];
  /** sha256 of the question set in order (ids, types, instructions, criteria, needs, isolation, group). */
  readonly hash: string;
  /** No calibration exists yet: the bands are provisional. */
  readonly calibrated: false;
};

export class DecisionDefinitionError extends Error {}

const QUESTION_ID = /^[A-Za-z0-9_.-]{1,64}$/;
const STATE_KEY = /^[A-Za-z0-9_.-]{1,64}$/;
/** A JSON object keeps the order of its keys only for keys that aren't array indexes, so an option can't look like one. */
const INDEX_LIKE = /^(?:0|[1-9]\d*)$/;

const blank = (value: unknown): boolean => typeof value !== "string" || value.trim() === "";

/** Why a question can't be asked, or undefined. Checked when a Definition is made, and again before each send. */
export function decisionQuestionProblem(question: DecisionQuestion): string | undefined {
  if (!QUESTION_ID.test(question.id ?? "")) return "a question id is not 1 to 64 letters, digits, _ . or -";
  if (blank(question.instructions)) return `question ${question.id} has no instructions`;
  if (question.group !== undefined && !QUESTION_ID.test(question.group)) return `question ${question.id}: a group is 1 to 64 letters, digits, _ . or -`;
  if (question.group !== undefined && question.isolated) return `question ${question.id}: a question is isolated or in a group, not both`;
  if (!Array.isArray(question.needs) || question.needs.length === 0 || !question.needs.every((key) => typeof key === "string" && STATE_KEY.test(key))) return `question ${question.id} names no valid state keys`;
  const band = question.abstainBelow;
  if (typeof band !== "number" || !Number.isFinite(band) || band <= 0.5 || band > 1) return `question ${question.id}: abstainBelow must be above 0.5 and at most 1`;
  switch (question.type) {
    case "noul":
      if (!question.criteria || blank(question.criteria.true) || blank(question.criteria.false)) return `question ${question.id}: a yes/no question needs both descriptions`;
      return undefined;
    case "choice": {
      const options = question.criteria;
      if (!Array.isArray(options) || options.length < DECISION_MIN_OPTIONS || options.length > DECISION_MAX_OPTIONS) return `question ${question.id}: a choice has ${DECISION_MIN_OPTIONS} to ${DECISION_MAX_OPTIONS} options`;
      const seen = new Set<string>();
      for (const entry of options) {
        if (!entry || blank(entry.option) || blank(entry.description)) return `question ${question.id}: an option or its description is blank`;
        if (INDEX_LIKE.test(entry.option)) return `question ${question.id}: an option can't be a plain number`;
        if (seen.has(entry.option)) return `question ${question.id}: an option is listed twice`;
        seen.add(entry.option);
      }
      return undefined;
    }
    case "score": {
      const levels = question.criteria;
      if (!Array.isArray(levels) || levels.length < DECISION_MIN_LEVELS || levels.length > DECISION_MAX_LEVELS) return `question ${question.id}: a score has ${DECISION_MIN_LEVELS} to ${DECISION_MAX_LEVELS} levels`;
      if (levels.some(blank)) return `question ${question.id}: a level's description is blank`;
      return undefined;
    }
    default:
      return `question ${(question as { id?: string }).id}: the type is not noul, choice or score`;
  }
}

/** The question set in a canonical form: what the hash covers. */
function canonical(questions: readonly DecisionQuestion[]): unknown[] {
  return questions.map((q) => [
    q.id,
    q.type,
    q.instructions,
    q.type === "noul" ? [q.criteria.true, q.criteria.false] : q.type === "choice" ? q.criteria.map((o) => [o.option, o.description]) : [...q.criteria],
    [...q.needs],
    q.isolated === true,
    q.group ?? null,
  ]);
}

export function decisionQuestionSetHash(questions: readonly DecisionQuestion[]): string {
  return createHash("sha256").update(JSON.stringify(canonical(questions))).digest("hex");
}

/**
 * Makes a Definition: every question checked (types, option and level counts, no blank description, a band
 * above 0.5 and at most 1), ids unique, at most DECISION_MAX_QUESTIONS in any one request (the shared one or a group). Throws
 * DecisionDefinitionError otherwise.
 */
export function defineDecision(input: { name: string; version: number; questions: readonly DecisionQuestion[] }): DecisionDefinition {
  if (blank(input.name)) throw new DecisionDefinitionError("a Definition needs a name");
  if (!Number.isInteger(input.version) || input.version < 1) throw new DecisionDefinitionError("a Definition's version is a whole number from 1");
  if (!Array.isArray(input.questions) || input.questions.length === 0) throw new DecisionDefinitionError("a Definition needs at least one question");
  const ids = new Set<string>();
  for (const question of input.questions) {
    const problem = decisionQuestionProblem(question);
    if (problem) throw new DecisionDefinitionError(problem);
    if (ids.has(question.id)) throw new DecisionDefinitionError(`question id ${question.id} is used twice`);
    ids.add(question.id);
  }
  const perRequest = new Map<string, number>();
  for (const q of input.questions) if (!q.isolated) perRequest.set(q.group ?? "", (perRequest.get(q.group ?? "") ?? 0) + 1);
  if ([...perRequest.values()].some((n) => n > DECISION_MAX_QUESTIONS)) throw new DecisionDefinitionError(`at most ${DECISION_MAX_QUESTIONS} questions share one request`);
  const questions = input.questions.map((q) => Object.freeze({ ...q, needs: Object.freeze([...q.needs]) })) as DecisionQuestion[];
  return Object.freeze({ name: input.name, version: input.version, questions: Object.freeze(questions), hash: decisionQuestionSetHash(questions), calibrated: false as const });
}

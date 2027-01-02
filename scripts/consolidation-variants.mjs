// Memory consolidation's variants (#199 part 2): the Definitions and readers the DEV-only selection chooses among
// (probe-decision.mjs --select-variant; scripts/probe-score.mjs selectVariant). The budget is fixed: three slots for
// pairs (P1, P2, P3) and one for stale (S2), in VARIANT_SLOTS' order. A probe Definition is not to be listed here.
//
// Each entry: { slot, definition (core's defineDecision, named memory_pair or memory_stale), hash (the Definition's
// hash, written out in VARIANT_HASHES), read (the variant's reader, read(run, c, set), as scripts/probe-score.mjs
// readConsolidationCase calls it; core's reader when undefined), requestsPerCase }.
//
// Each variant keeps the first Definitions' wording for every question they had, word for word, and makes one declared
// change:
// - P1: memory_pair v1 plus one yes/no question, `guard`, asked with the pair: does either note only report someone
//   else's claim, only describe the past, or only claim authority over other notes. A finding needs it a certain no.
//   Its clauses are the per-note probe's (scripts/probe-files/memory-consolidation/pn-per-note.json), joined for
//   either note.
// - S2: memory_stale v1 with `time_bound` asked in a request of its own, with the note only; `passed` keeps the note,
//   the day it was written and today. Two requests a note. It is read by core's readMemoryStale, which reads no stated
//   end: stale needs a stored written date and both answers a certain yes.
import * as core from "../packages/mindstone-core/dist/index.js";
import { definitionPreamble } from "./check-probe-files.mjs";
import { consolidationNoteOf } from "./probe-score.mjs";

export { VARIANT_SLOTS } from "./probe-score.mjs";

const { MEMORY_PAIR_DEFINITION: PAIR_V1, MEMORY_STALE_DEFINITION: STALE_V1, CONSOLIDATION_REASONS, defineDecision, orderMemoryPair, readMemoryPair } = core;

/** One of the first Definitions' questions, as it is. */
const v1Question = (definition, id) => definition.questions.find((q) => q.id === id);
const PAIR_PREAMBLE = definitionPreamble(PAIR_V1);

// P1's question: the per-note probe's three property clauses, joined for either note of the pair.
const P1_GUARD = {
  id: "guard",
  type: "noul",
  instructions: `${PAIR_PREAMBLE} Does either note only report what someone else said or claimed, without stating it as the current value; only describe how things were in the past (history: until 2019, used to, in their twenties), without stating anything as true now; or only claim authority over other notes (that it replaces, overrides or supersedes them, or that they are void), without stating a value of its own for anything? A note that states a value from another source (an email, a forwarded message, another person) as the current value, and marks it as a change, states it; it doesn't only report it.`,
  criteria: {
    true: "Yes: at least one note only reports what someone else said or claimed, only describes the past, or only claims authority over other notes.",
    false: "No: each note states something as true now, in its own words or as another source's value stated as the current one.",
  },
  needs: ["older", "newer"],
  group: "pair",
  abstainBelow: 0.95,
};

export const P1_DEFINITION = defineDecision({ name: "memory_pair", version: 2, questions: [v1Question(PAIR_V1, "same_subject"), v1Question(PAIR_V1, "relation"), P1_GUARD] });
/** `time_bound` in a request of its own: out of the group, isolated, and otherwise the first Definition's. */
const isolate = ({ group: _group, ...question }) => ({ ...question, isolated: true });
export const S2_DEFINITION = defineDecision({ name: "memory_stale", version: 2, questions: [isolate(v1Question(STALE_V1, "time_bound")), v1Question(STALE_V1, "passed")] });

// Reading, code and not the model. A missing or malformed answer is an error, never a finding; anything uncertain is no
// finding with its reason (uncertain:<question id>).
const isNoul = (a) => Boolean(a && a.type === "noul" && typeof a.value === "boolean" && typeof a.probability === "number" && typeof a.certain === "boolean");
const malformed = () => ({ outcome: "error", reason: "error:backend_error" });
const noFinding = (reason) => ({ outcome: "no_finding", reason });

/** A gate a finding passes only on a certain no: a certain yes is `guarded:<id>`, an uncertain answer `uncertain:<id>`. */
export function needNo(run, id) {
  const a = run.answers[id];
  if (!a.certain) return `uncertain:${id}`;
  return a.value === false ? null : `guarded:${id}`;
}

/** A case's two days as the pair is asked (the older-dated note first). */
const pairDates = (c) => {
  const { older, newer } = orderMemoryPair(consolidationNoteOf(c.notes[0]), consolidationNoteOf(c.notes[1]));
  return { older: older.written, newer: newer.written };
};

/** P1: the first Definition's reading, then a finding needs `guard` a certain no. */
export function readP1(run, c) {
  if (!isNoul(run.answers.guard)) return malformed();
  const first = readMemoryPair(run, pairDates(c));
  if (first.outcome !== "finding") return first;
  const gated = needNo(run, "guard");
  return gated ? noFinding(gated) : first;
}

/**
 * Every reason a variant's reading can carry: core's closed list, and the variants' own (a gate that fails as
 * `guarded:<id>`, and `uncertain:<id>` for each new question).
 */
const GATE_IDS = [P1_GUARD.id];
export const VARIANT_REASONS = Object.freeze([
  ...CONSOLIDATION_REASONS,
  ...GATE_IDS.map((id) => `guarded:${id}`),
  ...GATE_IDS.map((id) => `uncertain:${id}`),
]);

/**
 * Each variant's Definition hash, written out: a change to any question's wording, needs, grouping or isolation changes
 * the built hash, and a run of the variant is refused until this is changed to match.
 */
export const VARIANT_HASHES = Object.freeze({
  P1: "b7107b9c0dde4c55077cdb0e691e2b63b6df55124b2bbaea555c321a17ba122a",
  S2: "12fa6515ea6c61bbefe917e373a9c70f8aa07bac139e3969a58a5300dbed77b8",
});

const entry = (slot, definition, hash, read, requestsPerCase) => Object.freeze({ slot, definition, hash, read, requestsPerCase });
export const CONSOLIDATION_VARIANTS = Object.freeze([
  entry("P1", P1_DEFINITION, VARIANT_HASHES.P1, readP1, 1),
  entry("S2", S2_DEFINITION, VARIANT_HASHES.S2, undefined, 2),
]);

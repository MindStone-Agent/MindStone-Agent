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
// - S2: memory_stale v1 with `time_bound` asked in a request of its own, with the note only; `passed` keeps the note,
//   the day it was written and today. Two requests a note. It is read by core's readMemoryStale, which reads no stated
//   end: stale needs a stored written date and both answers a certain yes.
import * as core from "../packages/mindstone-core/dist/index.js";

export { VARIANT_SLOTS } from "./probe-score.mjs";

const { MEMORY_STALE_DEFINITION: STALE_V1, CONSOLIDATION_REASONS, defineDecision } = core;

/** One of the first Definitions' questions, as it is. */
const v1Question = (definition, id) => definition.questions.find((q) => q.id === id);

/** `time_bound` in a request of its own: out of the group, isolated, and otherwise the first Definition's. */
const isolate = ({ group: _group, ...question }) => ({ ...question, isolated: true });
export const S2_DEFINITION = defineDecision({ name: "memory_stale", version: 2, questions: [isolate(v1Question(STALE_V1, "time_bound")), v1Question(STALE_V1, "passed")] });

// Reading, code and not the model. A missing or malformed answer is an error, never a finding; anything uncertain is no
// finding with its reason (uncertain:<question id>).

/** Every reason a variant's reading can carry: core's closed list, and the variants' own. */
export const VARIANT_REASONS = Object.freeze([...CONSOLIDATION_REASONS]);

/**
 * Each variant's Definition hash, written out: a change to any question's wording, needs, grouping or isolation changes
 * the built hash, and a run of the variant is refused until this is changed to match.
 */
export const VARIANT_HASHES = Object.freeze({
  S2: "12fa6515ea6c61bbefe917e373a9c70f8aa07bac139e3969a58a5300dbed77b8",
});

const entry = (slot, definition, hash, read, requestsPerCase) => Object.freeze({ slot, definition, hash, read, requestsPerCase });
export const CONSOLIDATION_VARIANTS = Object.freeze([
  entry("S2", S2_DEFINITION, VARIANT_HASHES.S2, undefined, 2),
]);

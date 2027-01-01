// Memory consolidation's variants (#199 part 2): the Definitions and readers the DEV-only selection chooses among
// (probe-decision.mjs --select-variant; scripts/probe-score.mjs selectVariant). The budget is fixed: three slots for
// pairs (P1, P2, P3) and two for stale (S1, S2), in VARIANT_SLOTS' order. A probe Definition is not to be listed here.
//
// Each entry: { slot, definition (core's defineDecision, named memory_pair or memory_stale), read (the variant's reader,
// read(run, c, set), as scripts/probe-score.mjs readConsolidationCase calls it; core's reader when left out),
// requestsPerCase }. No variant is written yet: until one is, --select-variant refuses with "no variants registered".
export { VARIANT_SLOTS } from "./probe-score.mjs";

export const CONSOLIDATION_VARIANTS = Object.freeze([]);

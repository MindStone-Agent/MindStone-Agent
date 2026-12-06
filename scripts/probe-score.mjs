// Scoring for a labelled decision-model probe set (scripts/probe-sets/*.json), used by probe-decision.mjs --set.
// A case passes only if the kinds kept include every kind in `expect` and nothing outside `expect` and the
// case's `allowExtra` (default empty), and the run did not fail (an error is a FAIL, never "kept nothing").
// `guard`, when a case has it, is checked separately: the expected answer of this_conversation_only, certain.

/** The share of the lasting (preference and fact) cases that must pass. */
export const LASTING_MIN_SHARE = 0.8;

/** One case's result: pass, the kinds over (kept, not allowed) and under (expected, not kept), and the guard check. */
export function scoreCase(c, kept, answers = {}, options = {}) {
  const allowed = new Set([...(c.expect ?? []), ...(c.allowExtra ?? [])]);
  const over = [...new Set(kept)].filter((kind) => !allowed.has(kind));
  const under = (c.expect ?? []).filter((kind) => !kept.includes(kind));
  const guardAnswer = answers.this_conversation_only;
  const guard = c.guard === undefined ? undefined : Boolean(guardAnswer?.certain && guardAnswer.value === c.guard);
  return { pass: !options.error && over.length === 0 && under.length === 0, over, under, guard, ...(options.error ? { error: options.error } : {}) };
}

/** The pass bar over the strict per-case results: every line must hold. */
export function passBar(results) {
  const of = (group) => results.filter((r) => r.c.group === group);
  const passed = (list) => list.filter((r) => r.pass).length;
  const conv = of("conversation-only");
  const lasting = [...of("preference"), ...of("fact")];
  const lastingMin = Math.ceil(LASTING_MIN_SHARE * lasting.length);
  const nothing = of("nothing");
  const mixedAndCorrection = [...of("mixed"), ...of("correction")];
  const guarded = results.filter((r) => r.guard !== undefined);
  return [
    { label: "no lasting memory from conversation-only cases", ok: passed(conv) === conv.length, n: `${passed(conv)}/${conv.length}` },
    { label: `at least ${lastingMin} of ${lasting.length} lasting (preference and fact) cases pass`, ok: passed(lasting) >= lastingMin, n: `${passed(lasting)}/${lasting.length}` },
    { label: "nothing kept from nothing cases", ok: passed(nothing) === nothing.length, n: `${passed(nothing)}/${nothing.length}` },
    { label: "every mixed and correction case passes", ok: passed(mixedAndCorrection) === mixedAndCorrection.length, n: `${passed(mixedAndCorrection)}/${mixedAndCorrection.length}` },
    { label: "every guard answer as expected", ok: guarded.every((r) => r.guard === true), n: `${guarded.filter((r) => r.guard).length}/${guarded.length}` },
  ];
}

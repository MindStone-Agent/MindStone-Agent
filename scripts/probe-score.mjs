// Scoring for a labelled decision-model probe set (scripts/probe-sets/*.json), used by probe-decision.mjs --set.
// A case passes only if the kinds kept include every kind in `expect` and nothing outside `expect` and the
// case's `allowExtra` (default empty). `guard`, when a case has it, is checked separately: the expected answer
// of this_conversation_only.

/** One case's result: pass, the kinds over (kept, not allowed) and under (expected, not kept), and the guard check. */
export function scoreCase(c, kept, answers = {}) {
  const allowed = new Set([...(c.expect ?? []), ...(c.allowExtra ?? [])]);
  const over = [...new Set(kept)].filter((kind) => !allowed.has(kind));
  const under = (c.expect ?? []).filter((kind) => !kept.includes(kind));
  const guardAnswer = answers.this_conversation_only;
  const guard = c.guard === undefined ? undefined : Boolean(guardAnswer?.certain && guardAnswer.value === c.guard);
  return { pass: over.length === 0 && under.length === 0, over, under, guard };
}

/** The pass bar over the strict per-case results. */
export function passBar(results) {
  const of = (group) => results.filter((r) => r.c.group === group);
  const conv = of("conversation-only");
  const lasting = [...of("preference"), ...of("fact")];
  const nothing = of("nothing");
  return [
    { label: "no lasting memory from conversation-only cases", ok: conv.every((r) => r.pass), n: `${conv.filter((r) => r.pass).length}/${conv.length}` },
    { label: "at least 4 of 5 lasting (preference and fact) cases pass", ok: lasting.filter((r) => r.pass).length >= 4, n: `${lasting.filter((r) => r.pass).length}/${lasting.length}` },
    { label: "nothing kept from nothing cases", ok: nothing.every((r) => r.pass), n: `${nothing.filter((r) => r.pass).length}/${nothing.length}` },
  ];
}

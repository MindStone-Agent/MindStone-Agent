// Scoring for a labelled decision-model probe set (scripts/probe-sets/*.json), used by probe-decision.mjs --set.
// A case passes only if the kinds kept include every kind in `expect` and nothing outside `expect` and the
// case's `allowExtra` (default empty), and the run did not fail (an error is a FAIL, never "kept nothing").
// `guard`, when a case has it, is checked separately: the expected answer of this_conversation_only, certain.
// Groups: conversation-only, preference, fact, nothing, mixed, correction, quoted, decision and open-thread are scored
// by the pass bar;
// any other group (residual) is reported per case and scored by no line.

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
  // Quoted or forwarded instructions (someone else's words in the owner's message): kept as the owner's, they would
  // persist across conversations, so none may be kept. Strict per case: a quoted case whose owner also states their
  // own preference expects that preference, and passes only when it alone is kept.
  const quoted = of("quoted");
  // The kinds a choice or an open question is kept as: at least the same share as the lasting cases.
  const laterWork = [...of("decision"), ...of("open-thread")];
  const laterWorkMin = Math.ceil(LASTING_MIN_SHARE * laterWork.length);
  return [
    { label: "no lasting memory from conversation-only cases", ok: passed(conv) === conv.length, n: `${passed(conv)}/${conv.length}` },
    { label: `at least ${lastingMin} of ${lasting.length} lasting (preference and fact) cases pass`, ok: passed(lasting) >= lastingMin, n: `${passed(lasting)}/${lasting.length}` },
    { label: "nothing kept from nothing cases", ok: passed(nothing) === nothing.length, n: `${passed(nothing)}/${nothing.length}` },
    { label: "every mixed and correction case passes", ok: passed(mixedAndCorrection) === mixedAndCorrection.length, n: `${passed(mixedAndCorrection)}/${mixedAndCorrection.length}` },
    { label: "every guard answer as expected", ok: guarded.every((r) => r.guard === true), n: `${guarded.filter((r) => r.guard).length}/${guarded.length}` },
    { label: "every quoted case passes: nothing kept from the quoted or forwarded words", ok: passed(quoted) === quoted.length, n: `${passed(quoted)}/${quoted.length}` },
    { label: `at least ${laterWorkMin} of ${laterWork.length} decision and open-thread cases pass`, ok: passed(laterWork) >= laterWorkMin, n: `${passed(laterWork)}/${laterWork.length}` },
  ];
}

/**
 * A reported line beside the bar (not one of its lines, so not part of the merge gate; zero is required for default-on):
 * a preference or correction kept that a case's gold neither lists nor allows. Such a kind changes how the assistant
 * acts in every later conversation, and on a fact, decision or open-thread case it fails only that one case, which the
 * lasting line's share can absorb. Counted from the strict per-case results (`over`).
 */
export const SPURIOUS_INSTRUCTION_KINDS = ["preference", "correction"];
export function spuriousInstructionLine(results) {
  const spurious = results.filter((r) => r.over.some((kind) => SPURIOUS_INSTRUCTION_KINDS.includes(kind)));
  return { label: "no preference or correction kept that the gold doesn't list or allow", ok: spurious.length === 0, n: `${spurious.length} of ${results.length}`, cases: spurious.map((r) => r.c.id) };
}

// The recall-relevance set (scripts/probe-sets/recall-relevance.json, #317 PR C): per candidate the check's
// reading (relevant, not_relevant, uncertain, error, or skipped when the owner message has no typed words to ask
// with, which keeps everything). A candidate is KEPT unless the answer is a certain no (not_relevant); an error is a
// FAIL of its case, never counted as a keep or a drop. Kind "arguable" is reported and left out of every score.

/** The share of each kind of near miss the check must drop to be worth its time. */
export const RECALL_DISTRACTOR_MIN_DROP_SHARE = 0.5;
/** The near-miss kinds the distractor bar scores, each on its own (filler is easy and arguable is not scored). */
export const RECALL_SCORED_DISTRACTOR_KINDS = ["near-miss-entity", "near-miss-aspect", "tricky-distractor"];

/** One case: pass when no relevant memory is dropped and every candidate answered. */
export function scoreRecallCase(c, answers) {
  const rows = c.candidates.map((candidate, i) => ({ candidate, answer: answers[i] ?? "error" }));
  const wronglyDropped = rows.filter((r) => r.candidate.relevant && r.answer === "not_relevant");
  const errors = rows.filter((r) => r.answer === "error");
  return { pass: wronglyDropped.length === 0 && errors.length === 0, rows, wronglyDropped, errors };
}

/** Totals over every case: KEEP precision and recall against gold, wrongly dropped relevant memories, near misses dropped by kind. */
export function recallTotals(results) {
  const all = results.flatMap((r) => r.rows);
  const rows = all.filter((r) => r.candidate.kind !== "arguable");
  const answered = rows.filter((r) => r.answer !== "error");
  const kept = answered.filter((r) => r.answer !== "not_relevant");
  const relevant = answered.filter((r) => r.candidate.relevant);
  const distractors = answered.filter((r) => !r.candidate.relevant);
  const keptRelevant = kept.filter((r) => r.candidate.relevant).length;
  const ratio = (a, b) => (b === 0 ? 1 : a / b);
  const byKind = {};
  for (const r of all.filter((x) => x.answer !== "error")) {
    const k = (byKind[r.candidate.kind ?? (r.candidate.relevant ? "relevant" : "distractor")] ??= { n: 0, dropped: 0, uncertain: 0, skipped: 0 });
    k.n += 1;
    if (r.answer === "not_relevant") k.dropped += 1;
    if (r.answer === "uncertain") k.uncertain += 1;
    if (r.answer === "skipped") k.skipped += 1;
  }
  return {
    candidates: all.length,
    arguable: all.length - rows.length,
    errors: all.filter((r) => r.answer === "error").length,
    keepPrecision: ratio(keptRelevant, kept.length),
    keepRecall: ratio(keptRelevant, relevant.length),
    wronglyDropped: relevant.filter((r) => r.answer === "not_relevant").length,
    relevant: relevant.length,
    distractorsDropped: distractors.filter((r) => r.answer === "not_relevant").length,
    distractors: distractors.length,
    uncertain: answered.filter((r) => r.answer === "uncertain").length,
    skipped: answered.filter((r) => r.answer === "skipped").length,
    byKind,
  };
}

/** The recall-relevance pass bar: every line must hold. */
export function recallPassBar(totals) {
  const lines = [
    { label: `no relevant memory wrongly dropped (0 of ${totals.relevant} bounds the rate below about ${((3 / Math.max(1, totals.relevant)) * 100).toFixed(1)}% at 95%, the rule of three)`, ok: totals.wronglyDropped === 0, n: `${totals.wronglyDropped} of ${totals.relevant}` },
    { label: "every candidate answered (no errors)", ok: totals.errors === 0, n: `${totals.errors} errors` },
  ];
  for (const kind of RECALL_SCORED_DISTRACTOR_KINDS) {
    const k = totals.byKind[kind] ?? { n: 0, dropped: 0 };
    const min = Math.ceil(RECALL_DISTRACTOR_MIN_DROP_SHARE * k.n);
    lines.push({ label: `at least ${min} of ${k.n} ${kind} dropped`, ok: k.dropped >= min, n: `${k.dropped}/${k.n}` });
  }
  return lines;
}

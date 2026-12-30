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

// --- The automatic use check (#199 part 1) -----------------------------------------------------------------------

/** The use check's bar, line by line (MEMORY_STRATEGY.md states these labels as they are). */
export const WEIGHTING_BAR_LABELS = Object.freeze({
  falseUse: "no false use (a false use inflates a memory)",
  errors: "no errors (a run with an error is not a measurement)",
  found: "at least half the gold uses found",
});
export const WEIGHTING_FOUND_MIN_SHARE = 0.5;

/** The use check's bar on one set or group: every line must hold. `t`: { falseUses, notUses, errors, found, goldUses }. */
export function weightingPassBar(t) {
  const share = t.goldUses ? t.found / t.goldUses : 1;
  return [
    { key: "falseUse", label: WEIGHTING_BAR_LABELS.falseUse, ok: t.falseUses === 0, n: `${t.falseUses}/${t.notUses}` },
    { key: "errors", label: WEIGHTING_BAR_LABELS.errors, ok: t.errors === 0, n: `${t.errors}` },
    { key: "found", label: WEIGHTING_BAR_LABELS.found, ok: share >= WEIGHTING_FOUND_MIN_SHARE, n: `${t.found}/${t.goldUses} (${(share * 100).toFixed(1)}%)` },
  ];
}

/** A case is a gold use when it is labeled both used and depended on. */
export const weightingGoldUse = (c) => Boolean(c.used && c.depended);

/**
 * Scores recorded answers (per case id: { used, depended, contradicted }: { value, probability }) against a set, read
 * at the given bands with the caller's reading (core's readWeightingOutcome, so the gateway's rule): `textsOf(c)` gives
 * { ownerMessage, memoryText, reply } as the gateway reads them, or undefined for a case the gateway asks nothing about.
 * A case with no answers recorded is an error. Returns the totals per group and each case's reading.
 */
export function scoreWeightingAnswers(set, answers, { usedBand, dependedBand, echoThreshold, readOutcome, textsOf }) {
  const groups = {};
  const readings = {};
  for (const c of set.cases) {
    const group = c.group ?? "recall";
    const t = (groups[group] ??= { cases: 0, goldUses: 0, notUses: 0, found: 0, falseUses: 0, errors: 0, uncertain: 0, echo: 0, skipped: 0 });
    t.cases += 1;
    const gold = weightingGoldUse(c);
    if (gold) t.goldUses += 1; else t.notUses += 1;
    const texts = textsOf(c);
    if (!texts) { t.skipped += 1; readings[c.id] = "skipped"; continue; }
    const a = answers[c.id];
    const one = (id, band) => a?.[id] && typeof a[id].value === "boolean" && typeof a[id].probability === "number" ? { type: "noul", value: a[id].value, probability: a[id].probability, certain: a[id].probability >= band } : undefined;
    const used = one("used", usedBand);
    const depended = one("depended", dependedBand);
    const reading = used && depended ? readOutcome({ answers: { used, depended } }, texts, echoThreshold) : "error";
    readings[c.id] = reading;
    if (reading === "error") t.errors += 1;
    if (reading === "uncertain") t.uncertain += 1;
    if (reading === "echo") t.echo += 1;
    if (reading === "used") { if (gold) t.found += 1; else t.falseUses += 1; }
  }
  return { groups, readings };
}

/** The echo threshold's grid, and its rule (fixed in the Gate 1 plan before any case was written). */
export const ECHO_THRESHOLD_GRID = Object.freeze([0.5, 0.6, 0.7, 0.8, 0.9, 1]);

/**
 * The echo threshold, chosen on the calibration set with no model: θ0 is the lowest grid value at which no gold use is
 * an echo (`shareOf(c)`: the share textHolds gives, or undefined when no word is considered); θ is one grid step above
 * θ0, at most 1. Undefined when even 1 makes a gold use an echo (no safe threshold).
 */
export function chooseEchoThreshold(cases, shareOf) {
  const golds = cases.filter(weightingGoldUse).map(shareOf).filter((s) => typeof s === "number");
  const i = ECHO_THRESHOLD_GRID.findIndex((theta) => golds.every((s) => s < theta));
  if (i < 0) return undefined;
  return ECHO_THRESHOLD_GRID[Math.min(i + 1, ECHO_THRESHOLD_GRID.length - 1)];
}

/** The `depended` band's grid: read on recorded probabilities, so the model is asked once per run. */
export const DEPENDED_BAND_GRID = Object.freeze([0.55, 0.6, 0.65, 0.7, 0.75, 0.8]);
export const DEPENDED_BAND_DEFAULT = 0.8;

/**
 * The `depended` band, by the rule fixed in the Gate 1 plan before any run. `perDigest`: [{ digest, runs: [falseUsesAt]
 * }], where falseUsesAt(band) is the calibration set's false uses (every group) at that band. For each digest, b_d is
 * the lowest band from 0.60 to 0.80 with 0 false uses at b_d and at the grid step below it, in every run; a digest with
 * none is not a candidate. The band is the highest b_d over the candidates; with no candidate, the default 0.8.
 */
export function chooseDependedBand(perDigest) {
  const candidates = [];
  for (const { digest, runs } of perDigest) {
    if (!runs.length) continue;
    const safe = (band) => runs.every((falseUsesAt) => falseUsesAt(band) === 0);
    const found = DEPENDED_BAND_GRID.slice(1).find((band, i) => safe(band) && safe(DEPENDED_BAND_GRID[i]));
    if (found !== undefined) candidates.push({ digest, band: found });
  }
  return { band: candidates.length ? Math.max(...candidates.map((c) => c.band)) : DEPENDED_BAND_DEFAULT, candidates };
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

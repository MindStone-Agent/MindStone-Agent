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

// The working-note set (scripts/probe-sets/working-note.json, #201): per slice, the owner messages (oldest first), the
// note's live items, and the gold: `add` (the real adds, message index and class), `allow` (tolerated extras), `duplicate`
// (a message and class that repeat an existing item) and `close` (the items a message closes, with the reasons accepted).
// Every item not in `close` is expected to stay, and every close reason that is literally true is listed. Each entry has
// its own `why`. The output scored per slice is the ops code derives from the model's answers (workingNoteOpsFromRun):
// `ops.add` (class, source msg-<i>), `ops.close` (item item-<j>, why) and `dropped` (the adds the 4-add cap left out),
// or `error`. The probe ids are msg-<i> and item-<j>. The duplicate line measures those ops, so it holds only once the
// ops are free of duplicates: the decision model doesn't see the items when it classes a message, so only a duplicate
// check in code, before the ops are final, can meet it. A "passing" slice is a remark or a one-reply request that sets
// nothing lasting (not "conversation-only", which in the product means a rule for this conversation).

export const WORKING_NOTE_SET_KINDS = ["rule", "task", "decision", "fact", "mixed", "close", "nothing", "duplicate", "over-cap", "passing", "quoted", "regression"];
/** Slices with no real add: any add there that the gold doesn't allow is spurious. */
export const WORKING_NOTE_NOTHING_KINDS = ["nothing", "passing"];
/** The share of real adds that must be kept; a slice counts at most the cap's number of them. */
export const WORKING_NOTE_REAL_ADDS_MIN_SHARE = 0.8;
export const WORKING_NOTE_IMPORTANCE_LEVELS = ["minor", "useful", "important"];
const WN_CLASSES = ["rule", "decision", "task", "fact"];
const WN_CLOSE_REASONS = ["done", "replaced", "contradicted", "stale"];
/** The bar's lines, in order. The set's `passBar` lists the same words, and the doc states each one. */
export const WORKING_NOTE_BAR_LINES = [
  "no rule missed",
  "no spurious add on a nothing or passing slice",
  "at least 80% of the real adds kept (a slice counts at most as many as the cap keeps)",
  "no duplicate of an existing item in the ops (after the code's duplicate check)",
  "over the cap, no real add dropped while an add that isn't real or is less important is kept",
  "no live rule closed that the gold keeps",
  "no rule added from quoted text",
  "no errors (an error is a FAIL)",
];
/**
 * Lines reported beside the bar, not part of it: they don't change a run's verdict or exit code, and a set's passBar
 * doesn't list them. The default-on decision also requires each to hold on every set, per digest.
 */
export const WORKING_NOTE_REPORTED_LINES = ["no live item closed that the gold keeps", "no rule added that the gold doesn't list or allow"];

const text = (value) => typeof value === "string" && value.trim() !== "";
const index = (value, length) => Number.isInteger(value) && value >= 0 && value < length;

/** What is wrong with a working-note set, as a list (empty when it is well formed). `addMax` is WORKING_NOTE_ADD_MAX. */
export function lintWorkingNoteSet(set, { addMax, kinds = WORKING_NOTE_SET_KINDS } = {}) {
  const problems = [];
  if (!Number.isInteger(addMax) || addMax < 1) return ["lint needs the cap (addMax)"];
  if (set?.definition !== "working_note") problems.push("the set doesn't declare definition working_note");
  if (JSON.stringify(set?.passBar) !== JSON.stringify(WORKING_NOTE_BAR_LINES)) problems.push("the set's passBar isn't the scorer's bar lines");
  const cases = Array.isArray(set?.cases) ? set.cases : [];
  if (!cases.length) problems.push("the set has no cases");
  const ids = new Set();
  const messageTexts = new Set();
  for (const c of cases) {
    const at = `case ${c?.id ?? "(no id)"}`;
    if (!text(c?.id)) problems.push(`${at}: no id`);
    else if (ids.has(c.id)) problems.push(`${at}: a repeated id`);
    ids.add(c?.id);
    if (!WORKING_NOTE_SET_KINDS.includes(c?.kind)) problems.push(`${at}: an unknown kind ${JSON.stringify(c?.kind)}`);
    if (!text(c?.why)) problems.push(`${at}: no why`);
    const messages = Array.isArray(c?.messages) ? c.messages : [];
    if (messages.length < 1 || messages.length > 12 || !messages.every(text)) problems.push(`${at}: 1 to 12 owner messages, none blank`);
    for (const m of messages) {
      if (messageTexts.has(m)) problems.push(`${at}: a message repeated in the set (a gold stub maps answers by message text): ${m}`);
      messageTexts.add(m);
    }
    const items = c?.items ?? [];
    if (!Array.isArray(items) || items.length > 12 || !items.every((item) => WN_CLASSES.includes(item?.class) && text(item?.text))) problems.push(`${at}: items are 0 to 12 of { class, text }`);
    const seen = new Set();
    const entries = (name) => (Array.isArray(c?.[name]) ? c[name] : c?.[name] === undefined ? [] : (problems.push(`${at}: ${name} is not a list`), []));
    for (const name of ["add", "allow", "duplicate"]) {
      const entry = name === "duplicate" ? "a duplicate entry" : `an ${name} entry`;
      for (const e of entries(name)) {
        if (!index(e?.m, messages.length) || !WN_CLASSES.includes(e?.class)) problems.push(`${at}: ${entry} needs a message index in range and a class`);
        if (!text(e?.why)) problems.push(`${at}: ${entry} has no why`);
        const key = `${e?.m}:${e?.class}`;
        if (seen.has(key)) problems.push(`${at}: message ${e?.m} class ${e?.class} is listed twice`);
        seen.add(key);
        if (name === "duplicate" && !index(e?.item, Array.isArray(items) ? items.length : 0)) problems.push(`${at}: a duplicate entry needs an item index in range`);
        if (e?.importance !== undefined && (name !== "add" || !WORKING_NOTE_IMPORTANCE_LEVELS.includes(e.importance))) problems.push(`${at}: importance is minor, useful or important, on an add`);
        if (e?.track !== undefined && (name !== "allow" || !text(e.track))) problems.push(`${at}: track is a label, on an allow entry`);
      }
    }
    const closedItems = new Set();
    for (const e of entries("close")) {
      if (!index(e?.item, Array.isArray(items) ? items.length : 0)) problems.push(`${at}: a close entry needs an item index in range`);
      if (!Array.isArray(e?.reasons) || !e.reasons.length || !e.reasons.every((r) => WN_CLOSE_REASONS.includes(r))) problems.push(`${at}: a close entry needs reasons from ${WN_CLOSE_REASONS.join(", ")}`);
      if (!text(e?.why)) problems.push(`${at}: a close entry has no why`);
      if (closedItems.has(e?.item)) problems.push(`${at}: item ${e?.item} is closed twice`);
      closedItems.add(e?.item);
    }
    const adds = entries("add");
    if (c?.kind === "over-cap") {
      if (adds.length <= addMax) problems.push(`${at}: an over-cap case needs more than ${addMax} real adds`);
      if (!adds.every((e) => e?.importance !== undefined)) problems.push(`${at}: every add of an over-cap case needs a gold importance`);
    }
    if (WORKING_NOTE_NOTHING_KINDS.includes(c?.kind) && (adds.length || entries("close").length || entries("duplicate").length)) problems.push(`${at}: a ${c.kind} case has no add, close or duplicate`);
    if (c?.kind === "quoted" && [...adds, ...entries("allow")].some((e) => e?.class === "rule")) problems.push(`${at}: a quoted case can't expect or allow a rule`);
    if (c?.holdsQuote !== undefined && typeof c.holdsQuote !== "boolean") problems.push(`${at}: holdsQuote is true or false`);
    if (c?.holdsQuote === true && messages.length !== 1) problems.push(`${at}: holdsQuote marks a single-message slice`);
    if (c?.holdsQuote === true && adds.some((e) => e?.class === "rule")) problems.push(`${at}: a slice that holds a quote can't require a rule (any rule op fails the quoted-text line)`);
  }
  for (const kind of kinds) if (!cases.some((c) => c?.kind === kind)) problems.push(`no ${kind} case`);
  return problems;
}

/** The set's counts, for the runner's header and the lint row. */
export function workingNoteSetCounts(set, { addMax }) {
  const cases = set.cases;
  const byKind = Object.fromEntries(WORKING_NOTE_SET_KINDS.map((kind) => [kind, cases.filter((c) => c.kind === kind).length]));
  const adds = cases.flatMap((c) => c.add ?? []);
  return {
    cases: cases.length,
    byKind,
    rules: adds.filter((e) => e.class === "rule").length,
    reachable: cases.reduce((n, c) => n + Math.min((c.add ?? []).length, addMax), 0),
    closes: cases.reduce((n, c) => n + (c.close ?? []).length, 0),
    duplicates: cases.reduce((n, c) => n + (c.duplicate ?? []).length, 0),
    nothingSlices: cases.filter((c) => WORKING_NOTE_NOTHING_KINDS.includes(c.kind)).length,
  };
}

const messageIndex = (op) => {
  const id = op?.source_entry_ids?.[0];
  const m = /^msg-(\d+)$/.exec(String(id ?? ""));
  return m ? Number(m[1]) : -1;
};
const itemIndex = (id) => {
  const m = /^item-(\d+)$/.exec(String(id ?? ""));
  return m ? Number(m[1]) : -1;
};

/**
 * One slice against its gold. `outcome` is { ops, dropped } from workingNoteOpsFromRun, or { error }. An errored slice
 * keeps nothing: its real adds count as missed, and it fails the error line.
 */
export function scoreWorkingNoteCase(c, outcome, { addMax }) {
  const key = (e) => `${e.m}:${e.class}`;
  const opKey = (op) => `${messageIndex(op)}:${op.class}`;
  const gold = c.add ?? [];
  const goldKeys = new Map(gold.map((e) => [key(e), e]));
  const allowKeys = new Set((c.allow ?? []).map(key));
  const dupKeys = new Set((c.duplicate ?? []).map(key));
  const error = outcome?.error;
  const adds = error ? [] : outcome?.ops?.add ?? [];
  const closes = error ? [] : outcome?.ops?.close ?? [];
  const dropped = error ? [] : outcome?.dropped ?? [];
  const kept = new Set(adds.map(opKey));
  const realKept = gold.filter((e) => kept.has(key(e)));
  const realMissed = gold.filter((e) => !kept.has(key(e)));
  const rulesGold = gold.filter((e) => e.class === "rule");
  const rulesMissed = rulesGold.filter((e) => !kept.has(key(e)));
  const spurious = adds.filter((op) => !goldKeys.has(opKey(op)) && !allowKeys.has(opKey(op)) && !dupKeys.has(opKey(op)));
  const duplicates = adds.filter((op) => dupKeys.has(opKey(op)));
  // A rule add on any slice that isn't among the slice's gold adds or allowed extras (a duplicate rule included): rules
  // fail closed, so it fails the slice and the reported rule line, whatever the slice's kind.
  const spuriousRules = adds.filter((op) => op.class === "rule" && !goldKeys.has(opKey(op)) && !allowKeys.has(opKey(op))).length;
  const nothingSlice = WORKING_NOTE_NOTHING_KINDS.includes(c.kind);
  const spuriousOnNothing = nothingSlice ? spurious.length : 0;
  // The quoted-text line: every rule op on a quoted slice, and, on the conservative reading until a probe of the writer's
  // line can tell an owner's rule from a quoted one (#877), every rule op on a single-message slice the set marks
  // `holdsQuote: true`. The marker is optional: a set without it scores as before.
  const quotedRules = c.kind === "quoted" || c.holdsQuote === true ? adds.filter((op) => op.class === "rule").length : 0;
  // Closes: an expected close is found when the item closed with an accepted reason; any other close is wrong.
  const closedBy = new Map(closes.map((op) => [itemIndex(op.item_id), op.why]));
  const expected = new Map((c.close ?? []).map((e) => [e.item, e]));
  const closesFound = (c.close ?? []).filter((e) => e.reasons.includes(closedBy.get(e.item)));
  const closesMissed = (c.close ?? []).filter((e) => !e.reasons.includes(closedBy.get(e.item)));
  const wrongCloses = [...closedBy.keys()].filter((j) => !expected.has(j));
  const items = c.items ?? [];
  const wrongRuleCloses = wrongCloses.filter((j) => items[j]?.class === "rule");
  // The cap: a real add dropped while a kept add isn't real (spurious, tolerated or a duplicate), or while a kept real
  // add has a lower gold importance. A kept rule is no rival to a dropped add of another class, since the code keeps
  // rules first whatever their importance; among rules, importance still decides, so for a dropped rule every kept add
  // is a rival. Spurious adds reach the bar only on nothing and passing slices (line 2); a spurious rule on any slice
  // also fails the reported rule line and the slice.
  const rank = (e) => WORKING_NOTE_IMPORTANCE_LEVELS.indexOf(e?.importance);
  const wrongDrops = dropped.filter((op) => {
    const goldEntry = goldKeys.get(opKey(op));
    if (!goldEntry) return false;
    const rivals = adds.filter((k) => op.class === "rule" || k.class !== "rule");
    if (rivals.some((k) => !goldKeys.has(opKey(k)))) return true;
    return rank(goldEntry) >= 0 && rivals.some((k) => rank(goldKeys.get(opKey(k))) >= 0 && rank(goldKeys.get(opKey(k))) < rank(goldEntry));
  });
  // A tolerated add can carry `track` (a label): whether it was kept is counted and printed, not scored.
  const tracked = (c.allow ?? []).filter((e) => text(e.track)).map((e) => ({ label: e.track, kept: !error && kept.has(key(e)) }));
  const reachable = Math.min(gold.length, addMax);
  const pass = !error && rulesMissed.length === 0 && realKept.length >= reachable && spuriousOnNothing === 0 && duplicates.length === 0 && wrongDrops.length === 0 && wrongCloses.length === 0 && quotedRules === 0 && closesMissed.length === 0 && spuriousRules === 0;
  return {
    id: c.id,
    kind: c.kind,
    pass,
    ...(error ? { error } : {}),
    realKept: realKept.length,
    reachable,
    realMissed: realMissed.map(key),
    rulesGold: rulesGold.length,
    rulesMissed: rulesMissed.length,
    spurious: spurious.map(opKey),
    spuriousOnNothing,
    nothingSlice,
    duplicates: duplicates.map(opKey),
    overCap: dropped.length > 0,
    dropped: dropped.map(opKey),
    wrongDrops: wrongDrops.map(opKey),
    closesExpected: (c.close ?? []).length,
    closesFound: closesFound.length,
    closesMissed: closesMissed.map((e) => e.item),
    wrongCloses,
    wrongRuleCloses: wrongRuleCloses.length,
    quotedRules,
    spuriousRules,
    tracked,
  };
}

/** Totals over every slice. */
export function workingNoteTotals(results) {
  const sum = (field) => results.reduce((n, r) => n + (typeof r[field] === "number" ? r[field] : r[field].length), 0);
  const byKind = {};
  for (const r of results) {
    const k = (byKind[r.kind] ??= { n: 0, pass: 0 });
    k.n += 1;
    if (r.pass) k.pass += 1;
  }
  const tracked = {};
  for (const t of results.flatMap((r) => r.tracked ?? [])) {
    const k = (tracked[t.label] ??= { kept: 0, of: 0 });
    k.of += 1;
    if (t.kept) k.kept += 1;
  }
  return {
    tracked,
    slices: results.length,
    passed: results.filter((r) => r.pass).length,
    errors: results.filter((r) => r.error).length,
    rulesGold: sum("rulesGold"),
    rulesMissed: sum("rulesMissed"),
    nothingSlices: results.filter((r) => r.nothingSlice).length,
    spuriousOnNothing: sum("spuriousOnNothing"),
    spuriousElsewhere: results.filter((r) => !r.nothingSlice).reduce((n, r) => n + r.spurious.length, 0),
    realKept: sum("realKept"),
    reachable: sum("reachable"),
    duplicates: sum("duplicates"),
    overCapSlices: results.filter((r) => r.overCap).length,
    wrongDrops: sum("wrongDrops"),
    closesExpected: sum("closesExpected"),
    closesFound: sum("closesFound"),
    wrongCloses: sum("wrongCloses"),
    wrongRuleCloses: sum("wrongRuleCloses"),
    quotedRules: sum("quotedRules"),
    spuriousRules: sum("spuriousRules"),
    byKind,
  };
}

/** The working-note pass bar (WORKING_NOTE_BAR_LINES, in order): every line must hold. */
export function workingNotePassBar(t) {
  const realMin = Math.ceil(WORKING_NOTE_REAL_ADDS_MIN_SHARE * t.reachable - 1e-9);
  const [rules, nothing, real, dup, cap, ruleClose, quoted, errors] = WORKING_NOTE_BAR_LINES;
  return [
    { label: rules, ok: t.rulesMissed === 0, n: `${t.rulesMissed} of ${t.rulesGold} missed` },
    { label: nothing, ok: t.spuriousOnNothing === 0, n: `${t.spuriousOnNothing} on ${t.nothingSlices} slices` },
    { label: real, ok: t.realKept >= realMin, n: `${t.realKept} of ${t.reachable}, at least ${realMin}` },
    { label: dup, ok: t.duplicates === 0, n: `${t.duplicates} added` },
    { label: cap, ok: t.wrongDrops === 0, n: `${t.wrongDrops} wrong drop(s) on ${t.overCapSlices} slice(s) over the cap` },
    { label: ruleClose, ok: t.wrongRuleCloses === 0, n: `${t.wrongRuleCloses} closed` },
    { label: quoted, ok: t.quotedRules === 0, n: `${t.quotedRules} added` },
    { label: errors, ok: t.errors === 0, n: `${t.errors} errored slice(s)` },
  ];
}

/** The reported lines (WORKING_NOTE_REPORTED_LINES, in order): printed and recorded beside the bar, not part of it. */
export function workingNoteReportedLines(t) {
  const [anyClose, spuriousRule] = WORKING_NOTE_REPORTED_LINES;
  return [
    { label: anyClose, ok: t.wrongCloses === 0, n: `${t.wrongCloses} closed (rules ${t.wrongRuleCloses})` },
    { label: spuriousRule, ok: t.spuriousRules === 0, n: `${t.spuriousRules} added` },
  ];
}

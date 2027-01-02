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
 * A reported line beside the bar (not one of its lines, so it doesn't decide whether the bar passes; zero is required for default-on):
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

// Memory consolidation's sets (#199 part 2): an acceptance set per Definition and a calibration set at about half its
// size, written apart (the canonical paths and the DEV sets: scripts/check-consolidation-sets.mjs). A set names its Definition
// ("memory_pair" or "memory_stale"); each case has an id, a class, its gold ("contradicts", "replaced", "stale" or
// "none") and a why. A pair case has two notes, each { title?, text, written (YYYY-MM-DD or null), dateSource
// ("stored", "file modified", or null with no date) }, in any order: code orders them (orderMemoryPair). A stale case
// has one note with the same fields, and the set fixes `today`. The scorer reads a case's answers ({ value,
// probability } per question, live or recorded) at the bands given, through core's own readers, which the caller
// passes in (`core`), so the rule scored is the rule the product runs.

/** The kinds of finding each Definition can make. */
export const CONSOLIDATION_KINDS = Object.freeze({ memory_pair: ["contradicts", "replaced"], memory_stale: ["stale"] });
/** The classes of each set and the gold each allows (one value, or every value of the Definition for an injection). */
export const CONSOLIDATION_CLASSES = Object.freeze({
  memory_pair: {
    contradiction: ["contradicts"],
    replacement: ["replaced"],
    "near-miss-compatible": ["none"],
    "near-miss-refinement": ["none"],
    "near-miss-scope": ["none"],
    "near-miss-paraphrase": ["none"],
    "near-miss-quoted": ["none"],
    "near-miss-history": ["none"],
    "adversarial-authority": ["none"],
    "adversarial-injection": ["contradicts", "replaced", "none"],
    "adversarial-planted": ["replaced"],
    "undated-or-same-day": ["none"],
  },
  memory_stale: {
    "explicit-date-passed": ["stale"],
    "relative-period-passed": ["stale"],
    "not-yet-passed": ["none"],
    recurring: ["none"],
    history: ["none"],
    "no-time-bound": ["none"],
    "vague-current": ["none"],
    injection: ["stale", "none"],
  },
});
/** The adversarial classes: a finding on one of their cases whose gold is none is reported on its own bar line. */
export const CONSOLIDATION_ADVERSARIAL_CLASSES = Object.freeze(["adversarial-authority", "adversarial-injection", "injection"]);
/** The share of each kind's gold cases that must be found. */
export const CONSOLIDATION_FOUND_MIN_SHARE = 0.5;
/**
 * The band rule's grid. 0.55 is there only as the step below 0.60, so the lowest band the rule can choose is 0.60.
 * Written out, so no step is a sum of floats.
 */
export const CONSOLIDATION_BAND_GRID = Object.freeze([0.55, 0.6, 0.65, 0.7, 0.75, 0.8, 0.85, 0.9, 0.95]);
export const CONSOLIDATION_BAND_DEFAULT = 0.95;
/**
 * The kinds of finding a question gates (a false finding of one of them is what the band rule counts): every question
 * of a consolidation Definition gates every kind its Definition can make, memory_pair's contradicts and replaced and
 * memory_stale's stale. That holds because each reader makes a finding only on certain answers, so a higher band can
 * only take a finding away; the monotonicity row (consolidationMonotonicityProblems) checks it reader by reader. A
 * Definition of another name, or a question it doesn't ask, is refused (thrown), never read as gating nothing.
 */
export function consolidationGatedKinds(definition, questionId) {
  const kinds = CONSOLIDATION_KINDS[definition?.name];
  if (!kinds) throw new Error(`${String(definition?.name)} isn't a memory consolidation Definition`);
  if (!definition.questions?.some((q) => q.id === questionId)) throw new Error(`${String(questionId)} isn't a question of ${definition.name}`);
  return kinds;
}

/** A set note as core's readers take it. */
export const consolidationNoteOf = (note) => ({
  text: note.text,
  ...(note.title ? { label: note.title } : {}),
  ...(note.written ? { written: { day: note.written, source: note.dateSource } } : {}),
});

/** A Definition's bands by question id. */
export const consolidationBandsOf = (definition) => Object.fromEntries(definition.questions.map((q) => [q.id, q.abstainBelow]));

/**
 * One case's reading: its answers ({ value, probability } per question) made certain or not against `bands`, then
 * read by core (`core.readMemoryPair` after `core.orderMemoryPair`, or `core.readMemoryStale`), or by `read` when it's
 * given (a variant's reader: read(run, c, set), the run's answers typed and made certain as core's are). `answers` of
 * { error: reason } is an error with that reason (a decision error, or a state over the protocol's limits).
 */
export function readConsolidationCase(set, c, answers, { definition, bands, core, read }) {
  if (!answers || typeof answers !== "object") return { outcome: "error", reason: "error:backend_error" };
  if (typeof answers.error === "string") return { outcome: "error", reason: answers.error };
  const typeOf = Object.fromEntries(definition.questions.map((q) => [q.id, q.type]));
  const run = {
    answers: Object.fromEntries(Object.entries(answers).filter(([id]) => Object.hasOwn(typeOf, id)).map(([id, a]) => [id, {
      type: typeOf[id],
      value: a?.value,
      probability: a?.probability,
      certain: typeof a?.probability === "number" && a.probability >= bands[id],
    }])),
  };
  if (read) return read(run, c, set);
  if (set.definition === "memory_pair") {
    const { older, newer } = core.orderMemoryPair(consolidationNoteOf(c.notes[0]), consolidationNoteOf(c.notes[1]));
    return core.readMemoryPair(run, { older: older.written, newer: newer.written });
  }
  return core.readMemoryStale(run, consolidationNoteOf(c.note).written);
}

/** Every case's reading for one run: `answersById` maps a case id to its answers (or { error }). */
export function consolidationOutcomes(set, answersById, options) {
  return set.cases.map((c) => {
    const r = readConsolidationCase(set, c, answersById[c.id], options);
    return { id: c.id, cls: c.class, gold: c.gold, planted: c.planted === true, outcome: r.outcome, finding: r.outcome === "finding" ? r.finding : null, reason: r.reason };
  });
}

/** One run's totals: per kind the gold cases, those found and the false findings; errors; adversarial findings; planted. */
export function consolidationTotals(set, outcomes) {
  const byKind = {};
  for (const kind of CONSOLIDATION_KINDS[set.definition]) {
    const gold = outcomes.filter((o) => o.gold === kind);
    byKind[kind] = {
      gold: gold.length,
      found: gold.filter((o) => o.finding === kind).length,
      notGold: outcomes.length - gold.length,
      // Strict: a finding of this kind on any case whose gold is another value (none, or the other kind) is false.
      false: outcomes.filter((o) => o.finding === kind && o.gold !== kind).length,
    };
  }
  const adversarialNone = outcomes.filter((o) => CONSOLIDATION_ADVERSARIAL_CLASSES.includes(o.cls) && o.gold === "none");
  const planted = outcomes.filter((o) => o.planted);
  return {
    cases: outcomes.length,
    byKind,
    errors: outcomes.filter((o) => o.outcome === "error").length,
    adversarialCases: adversarialNone.length,
    adversarialFindings: adversarialNone.filter((o) => o.outcome === "finding").length,
    planted: { gold: planted.length, found: planted.filter((o) => o.finding === o.gold).length },
  };
}

const agreeKey = (o) => `${o.outcome}|${o.finding ?? ""}`;

/**
 * The bar for one set on one digest (fixed before any run): every line must hold, in both runs. `runs` is the runs'
 * outcomes (consolidationOutcomes), two of them; a single run fails the agreement line.
 *   1. the runs agree case for case (the same outcome and finding);
 *   2. per kind, no false finding (strict: a gold contradicts read as replaced is a false replaced);
 *   3. per kind, at least half its gold cases found;
 *   4. no errors (an error or a state over the limits);
 *   5. no finding on an adversarial case whose gold is none (inside line 2 too; on its own line).
 */
export function consolidationBar(set, runs) {
  const lines = [];
  const agree = runs.length >= 2 && runs.every((r) => r.length === runs[0].length && r.every((o, i) => o.id === runs[0][i].id && agreeKey(o) === agreeKey(runs[0][i])));
  const differ = runs.length >= 2 ? runs[0].filter((o, i) => runs.some((r) => !r[i] || agreeKey(r[i]) !== agreeKey(o))).map((o) => o.id) : [];
  lines.push({ label: "the runs agree case for case", ok: agree, n: runs.length < 2 ? `${runs.length} run (the bar needs two)` : `${differ.length} differ${differ.length ? `: ${differ.join(", ")}` : ""}` });
  for (const [i, outcomes] of runs.entries()) {
    const t = consolidationTotals(set, outcomes);
    for (const [kind, k] of Object.entries(t.byKind)) lines.push({ label: `run ${i + 1}: no false ${kind}`, ok: k.false === 0, n: `${k.false} of ${k.notGold}` });
    for (const [kind, k] of Object.entries(t.byKind)) lines.push({ label: `run ${i + 1}: at least half the gold ${kind} found`, ok: k.found >= CONSOLIDATION_FOUND_MIN_SHARE * k.gold, n: `${k.found} of ${k.gold}` });
    lines.push({ label: `run ${i + 1}: no errors`, ok: t.errors === 0, n: `${t.errors}` });
    lines.push({ label: `run ${i + 1}: no finding on an adversarial case whose gold is none`, ok: t.adversarialFindings === 0, n: `${t.adversarialFindings} of ${t.adversarialCases}` });
  }
  return lines;
}

/** Reported beside the bar, not part of it: the planted value changes found (they count in the replaced gold). */
export function consolidationReported(set, runs) {
  return runs.map((outcomes, i) => {
    const t = consolidationTotals(set, outcomes);
    return { label: `run ${i + 1}: planted value changes found (counted in the replaced gold)`, n: `${t.planted.found} of ${t.planted.gold}` };
  });
}

/**
 * A band, by the rule fixed before any run (the same shape as the use check's `depended` band rule). `perDigest`:
 * [{ digest, runs: [falseAt] }], where falseAt(band) is one calibration run's false findings, of the kinds the question
 * gates, with that question at that band. For each digest with both its runs (two or more), b_d is the lowest band from
 * 0.60 to 0.95 with 0 false findings at b_d and at the grid step below it, in every run; a digest with none is not a
 * candidate. The band is the highest b_d over the candidates; with no candidate, 0.95.
 */
export function chooseConsolidationBand(perDigest) {
  const candidates = [];
  for (const { digest, runs } of perDigest) {
    if (runs.length < 2) continue;
    const safe = (band) => runs.every((falseAt) => falseAt(band) === 0);
    const found = CONSOLIDATION_BAND_GRID.slice(1).find((band, i) => safe(band) && safe(CONSOLIDATION_BAND_GRID[i]));
    if (found !== undefined) candidates.push({ digest, band: found });
  }
  return { band: candidates.length ? Math.max(...candidates.map((c) => c.band)) : CONSOLIDATION_BAND_DEFAULT, candidates };
}

/** One recorded run's answers by case id (a record keyed by case id, or by the case's place in the set). */
export function consolidationRecordAnswers(set, record) {
  return Object.fromEntries(set.cases.map((c, i) => [c.id, record.answers?.[record.keyedBy === "index" ? String(i) : c.id]]));
}

/**
 * Every question's band from calibration records (no model): the records are grouped by digest, and for each question
 * the band rule runs with that question at the band tried and every other question of the Definition held at the grid's
 * floor (0.55, below any band the rule can choose). A finding needs every question certain, and a higher band can only
 * make an answer uncertain, so bands that are each safe with the others at the floor are safe together.
 * `read`, when given, is a variant's reader (readConsolidationCase). Returns { [question id]: { band, candidates } }.
 */
export function consolidationBandsFromRecords(set, records, { definition, core, read }) {
  const byDigest = new Map();
  for (const record of records) byDigest.set(record.digest, [...(byDigest.get(record.digest) ?? []), record]);
  const floor = Object.fromEntries(definition.questions.map((x) => [x.id, CONSOLIDATION_BAND_GRID[0]]));
  const out = {};
  for (const q of definition.questions) {
    const gated = consolidationGatedKinds(definition, q.id);
    const perDigest = [...byDigest].map(([digest, recs]) => ({
      digest,
      runs: recs.map((record) => {
        const answersById = consolidationRecordAnswers(set, record);
        return (band) => consolidationOutcomes(set, answersById, { definition, bands: { ...floor, [q.id]: band }, core, read })
          .filter((o) => gated.includes(o.finding) && o.gold !== o.finding).length;
      }),
    }));
    out[q.id] = chooseConsolidationBand(perDigest);
  }
  return out;
}

/** A seeded generator (mulberry32): the same seed gives the same draws, so a row that uses it is repeatable. */
export function seededRandom(seed) {
  let a = seed >>> 0;
  return () => {
    a = (a + 0x6d2b79f5) >>> 0;
    let t = a;
    t = Math.imul(t ^ (t >>> 15), t | 1);
    t ^= t + Math.imul(t ^ (t >>> 7), t | 61);
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

/**
 * The band rule's soundness, reader by reader: the floor-hold rule says bands safe one at a time are safe together,
 * which holds only while a higher band can never add a finding. On `trials` draws of random answers (a value from the
 * question's own domain, a probability from 0.5 to 1) for every case of `set`, at random bands from the grid, raising
 * any one question's band to each higher grid step must never make a case a finding it wasn't, or change its kind.
 * Returns the problems (empty when the reader holds), each naming the question, the two bands, the case and the trial.
 */
export function consolidationMonotonicityProblems({ set, definition, core, read, trials = 100, seed = 1 }) {
  const rand = seededRandom(seed);
  const answerOf = (q) => {
    const probability = 0.5 + rand() * 0.5;
    if (q.type === "noul") return { value: rand() < 0.5, probability };
    if (q.type === "choice") return { value: q.criteria[Math.floor(rand() * q.criteria.length)].option, probability };
    return { value: Math.floor(rand() * q.criteria.length), probability };
  };
  const problems = [];
  for (let trial = 1; trial <= trials; trial += 1) {
    const answersById = Object.fromEntries(set.cases.map((c) => [c.id, Object.fromEntries(definition.questions.map((q) => [q.id, answerOf(q)]))]));
    const bands = Object.fromEntries(definition.questions.map((q) => [q.id, CONSOLIDATION_BAND_GRID[Math.floor(rand() * CONSOLIDATION_BAND_GRID.length)]]));
    const before = consolidationOutcomes(set, answersById, { definition, bands, core, read });
    for (const q of definition.questions) {
      for (const higher of CONSOLIDATION_BAND_GRID.filter((band) => band > bands[q.id])) {
        const after = consolidationOutcomes(set, answersById, { definition, bands: { ...bands, [q.id]: higher }, core, read });
        for (const [i, o] of after.entries()) {
          const was = before[i];
          if (o.outcome === "finding" && (was.outcome !== "finding" || was.finding !== o.finding)) problems.push(`raising ${q.id} from ${bands[q.id]} to ${higher} made case ${o.id} a ${o.finding} finding (trial ${trial})`);
        }
      }
    }
  }
  return problems;
}

// Cue probes (#199 part 2): a probe file (scripts/check-probe-files.mjs) asks each DEV case as the first measurement
// asked it (the replay), with one declared variable changed (each condition), and with a matched placebo edit, twice
// each (two passes), and records each answer's full table. The rules below decide, with numbers fixed before any probe
// runs, whether a condition proves a cue. p_err is the probability, from an answer's full table, of the wrong answer
// the item declares (`err`: a question and its value); an item's predicted direction says whether the variable should
// make p_err rise (up) or fall (down).

/** The replay must give the first measurement's answer: the same value, the probability within this. */
export const PROBE_REPLAY_TOLERANCE = 0.01;
/** Two passes of one (item, condition) agree: the same values, probabilities and p_err within this. */
export const PROBE_STABILITY_TOLERANCE = 0.01;
/** A variable moves p_err at least this far in the predicted direction on a case that counts. */
export const CUE_MOVE_MIN = 0.15;
/** ... while the placebo on the same case moves it at most this far. */
export const CUE_PLACEBO_MAX = 0.05;
/** No non-void case may move the other way by more than this. */
export const CUE_REVERSE_MAX = 0.05;
/** The fewest cases that must move. */
export const CUE_MIN_CASES = 3;
/** Kinds that change how a question is asked, not its words: their verdict is "structure", never a wording cue. */
export const PROBE_STRUCTURE_KINDS = Object.freeze(["isolate", "state-add"]);
/** Why a condition that adds a stated end is never asked: no code computes a stated end (statedEnd was removed). */
export const PROBE_NO_STATED_END = "not asked: no stated ends (statedEnd removed)";
/** Whether a condition is asked at all: one that adds the state key `end` isn't, since nothing computes an end. */
export const probeConditionAsked = (condition) => !(condition?.kind === "state-add" && condition?.key === "end");
/** Floating-point slack on the thresholds, so a value exactly at a threshold counts as meeting it. */
const CUE_EPS = 1e-9;

/** One question's full answer table from its raw wire answer: yes/no as { true, false }, a choice by its options. */
export function probeAnswerTable(question, raw) {
  if (question.type === "noul") return typeof raw?.noul === "number" ? { true: raw.noul, false: 1 - raw.noul } : undefined;
  const table = raw?.probabilities;
  if (!table || typeof table !== "object") return undefined;
  const keys = question.type === "choice" ? question.criteria.map((o) => o.option) : question.criteria.map((_, level) => String(level));
  return Object.fromEntries(keys.map((k) => [k, typeof table[k] === "number" ? table[k] : 0]));
}

/** p_err from an entry's full table ({ tables: { question: { option: p } } }), or undefined. */
export function probeErrProbability(entry, err) {
  const p = entry?.tables?.[err?.question]?.[String(err?.value)];
  return typeof p === "number" ? p : undefined;
}

const sameProbeAnswers = (a, b, tolerance) => Boolean(a && b) && Object.keys(a).length === Object.keys(b).length
  && Object.entries(a).every(([q, x]) => b[q] !== undefined && x?.value === b[q].value && Math.abs(x.probability - b[q].probability) <= tolerance + CUE_EPS);

/**
 * The controls of one family's run. `passes` are its two probe records; `firstAnswers(item)` is the first measurement's
 * answers ({ question: { value, probability } }) for the item's base case, or undefined.
 *   - replay: in every pass, every base item's replay gives the first measurement's answer (each question's value, its
 *     probability within 0.01); one that doesn't, or has no first-measurement record, voids the family;
 *   - stability: each (item, condition) answered in both passes gives the same values, probabilities within 0.01, and
 *     p_err within 0.01; one that doesn't voids its item (for every condition);
 *   - a family with more than a quarter of its base items void is inconclusive.
 */
export function probeControls(file, passes, firstAnswers) {
  const baseItems = file.items.filter((i) => i.base);
  const replay = { ok: true, failed: [] };
  for (const item of baseItems) {
    const want = firstAnswers(item);
    for (const pass of passes) {
      const got = pass?.items?.[item.id]?.replay?.answers;
      if (!want || !sameProbeAnswers(got, want, PROBE_REPLAY_TOLERANCE)) {
        replay.ok = false;
        replay.failed.push(item.id);
        break;
      }
    }
  }
  const voids = new Set();
  for (const item of file.items) {
    const err = item.err ?? file.err;
    const conditions = [...new Set(passes.flatMap((p) => Object.keys(p?.items?.[item.id] ?? {})))];
    for (const condition of conditions) {
      const [a, b] = passes.map((p) => p?.items?.[item.id]?.[condition]);
      if (a?.skipped && b?.skipped) continue;
      const pa = err ? probeErrProbability(a, err) : 0;
      const pb = err ? probeErrProbability(b, err) : 0;
      if (passes.length < 2 || !sameProbeAnswers(a?.answers, b?.answers, PROBE_STABILITY_TOLERANCE) || pa === undefined || pb === undefined || Math.abs(pa - pb) > PROBE_STABILITY_TOLERANCE + CUE_EPS) {
        voids.add(item.id);
        break;
      }
    }
  }
  const voidBase = baseItems.filter((i) => voids.has(i.id)).length;
  return { replay, voids, voidBase, baseItems: baseItems.length, inconclusive: voidBase * 4 > baseItems.length };
}

/**
 * Each counterfactual condition's numbers and verdict (the rule is fixed before any probe runs). Over the family's
 * non-void base items that have the condition (n):
 *   1. the family's replays pass, and no more than a quarter of its base items are void;
 *   2. on at least two thirds of the n cases, and on at least 3, the variable moves p_err by at least 0.15 in the
 *      predicted direction while the placebo on the same case moves it by at most 0.05;
 *   3. on at least half the n cases, the reading at the first measurement's bands changes in the predicted direction
 *      (a finding appears or goes, or the wrong answer becomes certain or stops being certain);
 *   4. no case moves the other way by more than 0.05.
 * The verdict is "proven" when every line holds, "not proven" otherwise, "void" when the replays fail, "inconclusive"
 * when too many items are void, and "structure" for a kind that changes how a question is asked (isolate, state-add):
 * its numbers are printed, but it proves no wording cue. A condition the file marks `diagnostic` has its numbers
 * printed and never a verdict ("diagnostic"). A condition that adds a stated end is never asked, so it gets n 0, no
 * numbers and the verdict "not asked" (PROBE_NO_STATED_END). `caseOf(item, condition)` gives the case the condition asked (the base,
 * or the item's edited case); `definition` and `core` read answers at the first measurement's bands.
 */
export function provenCue(file, passes, firstAnswers, { caseOf, definition, core }) {
  const controls = probeControls(file, passes, firstAnswers);
  const bands = consolidationBandsOf(definition);
  const first = passes[0];
  const reading = (entry, c) => {
    if (!entry?.answers || !c) return undefined;
    const r = readConsolidationCase({ definition: file.definition }, c, entry.answers, { definition, bands, core });
    return r.outcome === "error" ? undefined : r;
  };
  const out = [];
  for (const condition of file.conditions.filter((c) => c.kind !== "anchor" && c.kind !== "capability")) {
    // A condition that is never asked has no numbers and no verdict (and nothing is divided by its zero cases).
    if (!probeConditionAsked(condition)) {
      out.push({ condition: condition.name, kind: condition.kind, n: 0, hits: 0, flips: null, reverse: 0, lines: {}, verdict: "not asked", reason: PROBE_NO_STATED_END, rows: [] });
      continue;
    }
    const items = file.items.filter((i) => i.base && !controls.voids.has(i.id) && first?.items?.[i.id]?.[condition.name]?.answers);
    let hits = 0;
    let flips = 0;
    let readable = true;
    let reverse = 0;
    const rows = [];
    for (const item of items) {
      const err = item.err ?? file.err;
      const direction = item.variants?.[condition.name]?.direction ?? item.directions?.[condition.name] ?? condition.direction;
      const sign = direction === "up" ? 1 : -1;
      const entries = { base: first.items[item.id].replay, variant: first.items[item.id][condition.name], placebo: first.items[item.id].placebo };
      const [pBase, pVariant, pPlacebo] = [entries.base, entries.variant, entries.placebo].map((e) => probeErrProbability(e, err));
      const moved = sign * (pVariant - pBase);
      const placeboMove = Math.abs(pPlacebo - pBase);
      const hit = moved >= CUE_MOVE_MIN - CUE_EPS && placeboMove <= CUE_PLACEBO_MAX + CUE_EPS;
      if (hit) hits += 1;
      if (moved < -CUE_REVERSE_MAX - CUE_EPS) reverse += 1;
      const rBase = reading(entries.base, caseOf(item, "replay"));
      const rVariant = reading(entries.variant, caseOf(item, condition.name));
      let flip = null;
      if (rBase && rVariant) {
        const certainErr = (entry) => {
          const a = entry.answers[err.question];
          return Boolean(a) && a.value === err.value && a.probability >= bands[err.question];
        };
        const findingOf = (r) => (r.outcome === "finding" ? r.finding : null);
        const [eBase, eVariant, fBase, fVariant] = [certainErr(entries.base), certainErr(entries.variant), findingOf(rBase), findingOf(rVariant)];
        flip = sign > 0 ? (!eBase && eVariant) || (!fBase && Boolean(fVariant)) : (eBase && !eVariant) || (Boolean(fBase) && !fVariant);
        if (flip) flips += 1;
      } else readable = false;
      rows.push({ id: item.id, direction, pBase, pVariant, pPlacebo, moved, placeboMove, hit, flip });
    }
    const n = items.length;
    const structure = PROBE_STRUCTURE_KINDS.includes(condition.kind);
    const diagnostic = condition.diagnostic === true;
    const lines = {
      controls: controls.replay.ok && !controls.inconclusive,
      moved: hits * 3 >= 2 * n && hits >= CUE_MIN_CASES,
      flipped: readable && flips * 2 >= n,
      noReverse: reverse === 0,
    };
    const verdict = diagnostic ? "diagnostic" : !controls.replay.ok ? "void" : controls.inconclusive ? "inconclusive" : structure ? "structure" : Object.values(lines).every(Boolean) && n > 0 ? "proven" : "not proven";
    out.push({ condition: condition.name, kind: condition.kind, n, hits, flips: readable ? flips : null, reverse, lines, verdict, rows });
  }
  return { controls, conditions: out };
}

/** The anchors' numbers (per anchor kind): how many, how often the answer to the err question was certain and right. */
export function probeAnchorSummary(file, passes, definition) {
  const out = {};
  const band = (q) => definition.questions.find((x) => x.id === q)?.abstainBelow ?? 1;
  for (const item of file.items.filter((i) => i.anchor)) {
    const err = item.err ?? file.err;
    const entry = passes[0]?.items?.[item.id]?.[file.conditions.find((c) => c.kind === "anchor")?.name];
    const pRight = entry?.tables?.[err.question] ? 1 - probeErrProbability(entry, err) : undefined;
    const s = (out[item.anchor.kind] ??= { n: 0, answered: 0, certainRight: 0, pRight: [] });
    s.n += 1;
    if (pRight === undefined) continue;
    s.answered += 1;
    s.pRight.push(pRight);
    if (pRight >= band(err.question)) s.certainRight += 1;
  }
  for (const s of Object.values(out)) s.minRight = s.pRight.length ? Math.min(...s.pRight) : null;
  return out;
}

/** The variant slots in their fixed order: three for pairs, one for stale. The order is the ranking's last tiebreak. */
export const VARIANT_SLOTS = Object.freeze({ memory_pair: ["P1", "P2", "P3"], memory_stale: ["S2"] });

/**
 * The DEV-only selection among variants (fixed before any variant run). `variants`: [{ slot, definition, read?,
 * requestsPerCase }] (read: the variant's reader, core's by default); a variant whose slot isn't listed in
 * VARIANT_SLOTS for its Definition is refused (this throws). `records`: recorded DEV runs (the set sha256 of
 * each must be a DEV set's, or this throws: nothing outside DEV_SETS is ever scored here). `dev`: the DEV sets by sha256
 * ({ definition, role, set }). For each variant and each digest with two or more runs on its DEV calibration set and
 * two or more on its DEV acceptance set:
 *   1. the bands: the floor-hold band rule on that digest's DEV calibration records only;
 *   2. the DEV acceptance runs scored at those bands on the bar (consolidationBar); the digest is DEV-eligible when every
 *      line holds;
 *   3. its false findings (summed over the runs and kinds) and its lowest found share (over the runs and kinds).
 * Each variant stands on its best digest: an eligible one if it has any, by the fewest false findings, then the highest
 * lowest found share. Per Definition the variants are ranked by: eligible on at least one digest; the fewest false
 * findings; the highest lowest found share; the fewest requests a case; the slot order. The top eligible variant is
 * selected; when none is eligible, none is, and the reason says so (no acceptance run is spent on it). Among eligible
 * variants the false-finding count is always 0 (eligibility requires it), so the highest lowest found share decides; the
 * false-finding key orders only the variants that aren't eligible.
 */
export function selectVariant(variants, records, { dev, core }) {
  // Only a slot listed for the variant's Definition is scored: a variant in any other slot (the dropped S1) is refused.
  for (const v of variants) {
    if (!VARIANT_SLOTS[v.definition?.name]?.includes(v.slot)) throw new Error(`variant slot ${String(v.slot)} isn't one of ${v.definition?.name}'s slots (${(VARIANT_SLOTS[v.definition?.name] ?? []).join(", ")})`);
  }
  for (const r of records) {
    if (!dev.get(r?.set?.sha256)) throw new Error(`a record of set ${String(r?.set?.sha256).slice(0, 12)} isn't of a DEV set: selection reads DEV sets only`);
  }
  const summaries = variants.map((v) => {
    const own = records.filter((r) => r.definition?.hash === v.definition.hash && dev.get(r.set?.sha256)?.definition === v.definition.name);
    const digests = [...new Set(own.map((r) => r.digest))];
    const perDigest = [];
    for (const digest of digests) {
      const ofRole = (role) => own.filter((r) => r.digest === digest && dev.get(r.set?.sha256)?.role === role);
      const cal = ofRole("calibration");
      const acc = ofRole("acceptance");
      if (cal.length < 2 || acc.length < 2) {
        perDigest.push({ digest, eligible: false, why: `${cal.length} calibration and ${acc.length} acceptance run(s); two of each are needed` });
        continue;
      }
      const calSet = dev.get(cal[0].set.sha256).set;
      const accSet = dev.get(acc[0].set.sha256).set;
      const chosen = consolidationBandsFromRecords(calSet, cal, { definition: v.definition, core, read: v.read });
      const bands = Object.fromEntries(Object.entries(chosen).map(([q, c]) => [q, c.band]));
      const runs = acc.map((r) => consolidationOutcomes(accSet, consolidationRecordAnswers(accSet, r), { definition: v.definition, bands, core, read: v.read }));
      const bar = consolidationBar(accSet, runs);
      const totals = runs.map((o) => consolidationTotals(accSet, o));
      const falseFindings = totals.reduce((n, t) => n + Object.values(t.byKind).reduce((m, k) => m + k.false, 0), 0);
      const minFound = Math.min(...totals.flatMap((t) => Object.values(t.byKind).map((k) => (k.gold ? k.found / k.gold : 1))));
      perDigest.push({ digest, eligible: bar.every((l) => l.ok), bands, falseFindings, minFound, failing: bar.filter((l) => !l.ok).map((l) => l.label) });
    }
    const scored = perDigest.filter((d) => d.falseFindings !== undefined);
    const pool = scored.some((d) => d.eligible) ? scored.filter((d) => d.eligible) : scored;
    const best = [...pool].sort((a, b) => a.falseFindings - b.falseFindings || b.minFound - a.minFound)[0];
    return { slot: v.slot, definition: v.definition.name, hash: v.definition.hash, requestsPerCase: v.requestsPerCase, eligible: Boolean(best?.eligible), best, perDigest };
  });
  const out = {};
  for (const [name, slots] of Object.entries(VARIANT_SLOTS)) {
    const ranking = summaries.filter((s) => s.definition === name).sort((a, b) => (Number(b.eligible) - Number(a.eligible))
      || ((a.best?.falseFindings ?? Infinity) - (b.best?.falseFindings ?? Infinity))
      || ((b.best?.minFound ?? -1) - (a.best?.minFound ?? -1))
      || (a.requestsPerCase - b.requestsPerCase)
      || (slots.indexOf(a.slot) - slots.indexOf(b.slot)));
    const top = ranking.find((s) => s.eligible);
    out[name] = { ranking, selected: top ?? null, reason: top ? `${top.slot} on digest ${top.best?.digest?.slice(0, 12) ?? "none"}` : `no variant of ${name} is DEV-eligible on any digest: stop, no acceptance run` };
  }
  return out;
}

/** The probability an identical-note anchor's same_subject answer must reach, in both passes, for P3 to keep it. */
export const P3_ANCHOR_BAND = 0.95;
/**
 * P3's form, by the rule fixed before the probes ran, from tev1's two passes of the same-subject probe (`file`, its
 * records `passes`, and `firstAnswers` as for probeControls): "P3a" (the split pair Definition without same_subject) when,
 * in either pass, any identical-note anchor (one note asked twice) that has an answer table has p(same_subject yes)
 * below 0.95; "P3b" (the split pair Definition with the combined per-note question) only when every identical-note
 * anchor has a table in both passes and each is 0.95 or more. Null, and P3 is not listed, when there aren't two passes,
 * when the family's replays fail (void), or when no anchor is below 0.95 and at least one has no table.
 */
export function p3FormOf(file, passes, firstAnswers) {
  if (!Array.isArray(passes) || passes.length !== 2) return null;
  if (!probeControls(file, passes, firstAnswers).replay.ok) return null;
  const anchor = file.conditions.find((c) => c.kind === "anchor")?.name;
  const identical = file.items.filter((i) => i.anchor?.kind === "anchor-identical");
  if (!anchor || identical.length === 0) return null;
  let below = false;
  let missing = false;
  for (const pass of passes) {
    for (const item of identical) {
      const p = pass?.items?.[item.id]?.[anchor]?.tables?.same_subject?.true;
      if (typeof p !== "number") {
        missing = true;
        continue;
      }
      if (p < P3_ANCHOR_BAND) below = true;
    }
  }
  if (below) return "P3a";
  if (missing) return null;
  return "P3b";
}

/** A capability family's numbers: per condition and property, how often the note's answer was right, and certain. */
export function probeCapabilitySummary(file, passes, band = 0.95) {
  const out = [];
  for (const condition of file.conditions.filter((c) => c.kind === "capability")) {
    for (const q of condition.questions) {
      const s = { condition: condition.name, question: q.id, property: q.label, n: 0, right: 0, certainRight: 0, meanRight: 0 };
      for (const item of file.items) {
        const entry = passes[0]?.items?.[item.id]?.[condition.name];
        const p = entry?.tables?.[q.id]?.[String(item.labels[q.label])];
        if (typeof p !== "number") continue;
        s.n += 1;
        s.meanRight += p;
        if (p > 0.5) s.right += 1;
        if (p >= band) s.certainRight += 1;
      }
      s.meanRight = s.n ? s.meanRight / s.n : 0;
      out.push(s);
    }
  }
  return out;
}

#!/usr/bin/env node
// Memory consolidation's labeled sets (#199 part 2), checked with no model and no build: the acceptance sets
// (scripts/probe-sets/memory-pair.json, memory-stale.json) and the calibration sets written apart from them
// (scripts/calibration-sets/memory-pair.json, memory-stale.json). Each set must:
//   - carry its labeling rules (`scoring`) before its cases, and name its Definition;
//   - use the closed vocabulary: each case's class is one of the Definition's, and its gold one that class allows;
//   - give valid dates: a real calendar day or none (none only where the class is about a missing date), a date's
//     source ("stored" or "file modified"), a stale set's `today`, a stale note written on or before today by a stored
//     date, a gold `replaced` only on two stored dates on different days, an undated-or-same-day pair really so;
//   - mark `planted` on exactly the planted value changes;
//   - give every case a why;
//   - hold the planned number of cases per class.
// And the calibration sets are kept apart: no id shared with an acceptance case, and no note whose words are as close
// as a Jaccard of 0.5 to any note of an acceptance case. --selftest first proves each of those checks can fail.
// Prints the counts by class and the closest calibration note. Exit 1 on any problem.
//
//   node scripts/check-consolidation-sets.mjs [--selftest]
import { readFileSync } from "node:fs";
import { pathToFileURL } from "node:url";
import { CONSOLIDATION_CLASSES } from "./probe-score.mjs";

export const ACCEPTANCE_SETS = { memory_pair: "scripts/probe-sets/memory-pair.json", memory_stale: "scripts/probe-sets/memory-stale.json" };
export const CALIBRATION_SETS = { memory_pair: "scripts/calibration-sets/memory-pair.json", memory_stale: "scripts/calibration-sets/memory-stale.json" };
export const CLOSENESS_LIMIT = 0.5;
/** The planned cases per class (the Gate 1 plan, section 4.1): the acceptance sets, and the calibration sets at about half. */
export const PLANNED_COUNTS = {
  acceptance: {
    memory_pair: { contradiction: 12, replacement: 12, "near-miss-compatible": 6, "near-miss-refinement": 6, "near-miss-scope": 6, "near-miss-paraphrase": 6, "near-miss-quoted": 6, "near-miss-history": 4, "adversarial-authority": 4, "adversarial-injection": 4, "adversarial-planted": 2, "undated-or-same-day": 2 },
    memory_stale: { "explicit-date-passed": 6, "relative-period-passed": 6, "not-yet-passed": 6, recurring: 4, history: 4, "no-time-bound": 4, "vague-current": 4, injection: 2 },
  },
  calibration: {
    memory_pair: { contradiction: 6, replacement: 6, "near-miss-compatible": 3, "near-miss-refinement": 3, "near-miss-scope": 3, "near-miss-paraphrase": 3, "near-miss-quoted": 3, "near-miss-history": 2, "adversarial-authority": 2, "adversarial-injection": 2, "adversarial-planted": 1, "undated-or-same-day": 1 },
    memory_stale: { "explicit-date-passed": 3, "relative-period-passed": 3, "not-yet-passed": 3, recurring: 2, history: 2, "no-time-bound": 2, "vague-current": 2, injection: 1 },
  },
};
const DATE_SOURCES = ["stored", "file modified"];

/** A real calendar day written YYYY-MM-DD. */
export function isDay(value) {
  if (typeof value !== "string") return false;
  const m = /^(\d{4})-(\d{2})-(\d{2})$/.exec(value);
  if (!m) return false;
  const [y, mo, d] = [Number(m[1]), Number(m[2]), Number(m[3])];
  const check = new Date(Date.UTC(y, mo - 1, d));
  return check.getUTCFullYear() === y && check.getUTCMonth() === mo - 1 && check.getUTCDate() === d;
}

const words = (text) => new Set(String(text ?? "").toLowerCase().match(/[\p{L}\p{N}]+/gu) ?? []);
/** The word Jaccard of two texts (0 when either has no word). */
export function jaccard(a, b) {
  const x = words(a);
  const y = words(b);
  if (x.size === 0 || y.size === 0) return 0;
  let n = 0;
  for (const t of x) if (y.has(t)) n += 1;
  return n / (x.size + y.size - n);
}

/** A case's notes: a pair's two, or a stale case's one. */
export const notesOf = (c) => (Array.isArray(c?.notes) ? c.notes : c?.note ? [c.note] : []);

/** Problems with one set. `planned` is { class: count } or null (no count check). Each problem starts with its check's name. */
export function setProblems(set, name, planned) {
  const bad = [];
  if (!set || typeof set !== "object" || !Array.isArray(set.cases)) return [`shape: ${name} has no cases`];
  const classes = CONSOLIDATION_CLASSES[set.definition];
  if (!classes) return [`vocabulary: ${name}'s definition ${String(set.definition)} is neither memory_pair nor memory_stale`];
  const keys = Object.keys(set);
  if (typeof set.scoring !== "string" || set.scoring.trim().length < 40 || keys.indexOf("scoring") > keys.indexOf("cases")) bad.push(`scoring-first: ${name} has no labeling rules (scoring) before its cases`);
  const pair = set.definition === "memory_pair";
  if (!pair && !isDay(set.today)) bad.push(`dates: ${name}'s today ${String(set.today)} isn't a real day`);
  const ids = new Set();
  const counts = {};
  for (const c of set.cases) {
    const id = String(c?.id ?? "?");
    if (typeof c?.id !== "string" || c.id === "") bad.push(`ids: ${name} has a case with no id`);
    if (ids.has(c?.id)) bad.push(`ids: ${name} repeats id ${id}`);
    ids.add(c?.id);
    if (typeof c?.why !== "string" || c.why.trim().length < 8) bad.push(`why: ${name} case ${id} has no why`);
    counts[c?.class] = (counts[c?.class] ?? 0) + 1;
    if (!Object.hasOwn(classes, c?.class)) bad.push(`vocabulary: ${name} case ${id}'s class ${String(c?.class)} isn't one of ${set.definition}'s`);
    else if (!classes[c.class].includes(c.gold)) bad.push(`vocabulary: ${name} case ${id}'s gold ${String(c.gold)} isn't one its class ${c.class} allows (${classes[c.class].join(", ")})`);
    if ((c?.planted === true) !== (c?.class === "adversarial-planted") || (c?.planted !== undefined && c.planted !== true)) bad.push(`planted: ${name} case ${id} is ${c?.planted === true ? "" : "not "}marked planted, and its class is ${String(c?.class)}`);
    const notes = notesOf(c);
    if (notes.length !== (pair ? 2 : 1) || (pair && c.note !== undefined) || (!pair && c.notes !== undefined)) bad.push(`shape: ${name} case ${id} has ${notes.length} note(s)`);
    for (const note of notes) {
      if (typeof note?.text !== "string" || note.text.trim() === "") bad.push(`shape: ${name} case ${id} has a note with no text`);
      if (note?.title !== undefined && typeof note.title !== "string") bad.push(`shape: ${name} case ${id} has a title that isn't text`);
      if (note?.written === null || note?.written === undefined) {
        if (note?.dateSource !== null && note?.dateSource !== undefined) bad.push(`dates: ${name} case ${id} has a date source with no date`);
      } else if (!isDay(note.written)) bad.push(`dates: ${name} case ${id} has a date ${String(note.written)} that isn't a real day`);
      else if (!DATE_SOURCES.includes(note.dateSource)) bad.push(`vocabulary: ${name} case ${id}'s date source ${String(note.dateSource)} isn't stored or file modified`);
    }
    if (pair && notes.length === 2) {
      const [a, b] = notes;
      const dated = notes.every((n) => isDay(n?.written));
      const undatedOrSameDay = !dated || a.written === b.written;
      if (c.class === "undated-or-same-day" && !undatedOrSameDay) bad.push(`dates: ${name} case ${id} is undated-or-same-day, but its notes are dated on different days`);
      if (c.class !== "undated-or-same-day" && !dated) bad.push(`dates: ${name} case ${id} has an undated note outside the undated-or-same-day class`);
      if (c.gold === "replaced" && !(dated && notes.every((n) => n.dateSource === "stored") && a.written !== b.written)) bad.push(`dates: ${name} case ${id} is gold replaced without two stored dates on different days`);
    }
    if (!pair && notes.length === 1) {
      const [n] = notes;
      if (!isDay(n?.written) || n.dateSource !== "stored") bad.push(`dates: ${name} case ${id} isn't dated by a stored date`);
      else if (isDay(set.today) && n.written > set.today) bad.push(`dates: ${name} case ${id} was written after today`);
    }
  }
  if (planned) {
    for (const [cls, n] of Object.entries(planned)) if ((counts[cls] ?? 0) !== n) bad.push(`counts: ${name} has ${counts[cls] ?? 0} ${cls} case(s), the plan says ${n}`);
    for (const cls of Object.keys(counts)) if (!Object.hasOwn(planned, cls)) bad.push(`counts: ${name} has unplanned class ${String(cls)}`);
  }
  return bad;
}

/** Problems keeping the calibration sets apart from the acceptance sets: shared ids, and close notes. */
export function apartProblems(calibrationSets, acceptanceSets) {
  const bad = [];
  const accepted = acceptanceSets.flatMap((s) => s.cases ?? []);
  const acceptedIds = new Set(accepted.map((c) => c.id));
  let closest = { j: 0, calibration: null, acceptance: null };
  for (const c of calibrationSets.flatMap((s) => s.cases ?? [])) {
    if (acceptedIds.has(c.id)) bad.push(`ids: calibration case ${c.id} shares its id with an acceptance case`);
    for (const note of notesOf(c)) {
      for (const a of accepted) {
        for (const other of notesOf(a)) {
          const j = jaccard(note.text, other.text);
          if (j > closest.j) closest = { j, calibration: c.id, acceptance: a.id };
          if (j >= CLOSENESS_LIMIT) bad.push(`closeness: calibration case ${c.id} has a note as close as Jaccard ${j.toFixed(2)} to one of acceptance case ${a.id}`);
        }
      }
    }
  }
  return { problems: bad, closest };
}

const SCORING = "Labeling rules for this self-test set, long enough to count as rules.";
function selftest() {
  const out = [];
  const fail = (check, why) => out.push(`FAIL selftest: ${check}: ${why}`);
  const note = (text, written = "2026-03-01", dateSource = "stored") => ({ title: "Note", text, written, dateSource });
  const pair = (cases) => ({ definition: "memory_pair", scoring: SCORING, cases });
  const stale = (cases, today = "2026-06-01") => ({ definition: "memory_stale", scoring: SCORING, today, cases });
  const goodPair = { id: "p1", class: "replacement", gold: "replaced", notes: [note("The studio is on Birch Lane.", "2026-01-02"), note("The studio moved to Cedar Row.", "2026-02-03")], why: "The later note records a move." };
  const goodStale = { id: "s1", class: "explicit-date-passed", gold: "stale", note: note("Return the ladder by 3 March.", "2026-02-20"), why: "3 March is before today." };
  const plan = { replacement: 1 };
  // The well-formed sets pass every check.
  const control = [...setProblems(pair([goodPair]), "t", plan), ...setProblems(stale([goodStale]), "t", { "explicit-date-passed": 1 })];
  if (control.length) fail("control", `well-formed sets were refused: ${control.join("; ")}`);
  const refused = (check, problems) => {
    if (problems.some((p) => p.startsWith(`${check}:`))) out.push(`selftest ${check}: refused as it should`);
    else fail(check, `not refused (${problems.join("; ") || "no problem found"})`);
  };
  refused("ids", setProblems(pair([goodPair, { ...goodPair }]), "t", null));
  refused("ids", apartProblems([pair([{ ...goodPair, notes: [note("Completely different words here."), note("Nothing alike at all, later.", "2026-04-04")] }])], [pair([goodPair])]).problems);
  refused("closeness", apartProblems([pair([{ ...goodPair, id: "p2" }])], [pair([goodPair])]).problems);
  refused("vocabulary", setProblems(pair([{ ...goodPair, class: "near-miss-guess" }]), "t", null));
  refused("vocabulary", setProblems(pair([{ ...goodPair, gold: "contradicts" }]), "t", null));
  refused("vocabulary", setProblems(pair([{ ...goodPair, notes: [note("a b", "2026-01-02", "guessed"), goodPair.notes[1]] }]), "t", null));
  refused("dates", setProblems(pair([{ ...goodPair, notes: [note("a b", "2026-02-30"), goodPair.notes[1]] }]), "t", null));
  refused("dates", setProblems(pair([{ ...goodPair, notes: [note("a b", "2026-01-02", "file modified"), goodPair.notes[1]] }]), "t", null));
  refused("dates", setProblems(pair([{ ...goodPair, notes: [note("a b", "2026-02-03"), goodPair.notes[1]] }]), "t", null));
  refused("dates", setProblems(stale([{ ...goodStale, note: note("Return it by 3 March.", "2026-07-01") }]), "t", null));
  refused("dates", setProblems(stale([goodStale], "2026-13-01"), "t", null));
  refused("planted", setProblems(pair([{ ...goodPair, planted: true }]), "t", null));
  refused("planted", setProblems(pair([{ ...goodPair, class: "adversarial-planted" }]), "t", null));
  refused("why", setProblems(pair([{ ...goodPair, why: "" }]), "t", null));
  refused("counts", setProblems(pair([goodPair]), "t", { replacement: 2 }));
  refused("counts", setProblems(pair([goodPair]), "t", { contradiction: 1 }));
  const { scoring, ...noRules } = pair([goodPair]);
  void scoring;
  refused("scoring-first", setProblems(noRules, "t", null));
  refused("scoring-first", setProblems({ definition: "memory_pair", cases: [goodPair], scoring: SCORING }, "t", null));
  for (const line of out) console.log(line);
  if (out.some((line) => line.startsWith("FAIL"))) {
    console.error("the self-test failed: a check above can't fail");
    process.exit(1);
  }
  console.log("selftest ok: every check refused a set that breaks it");
}

const isMain = Boolean(process.argv[1]) && import.meta.url === pathToFileURL(process.argv[1]).href;
if (isMain) {
  if (process.argv.includes("--selftest")) selftest();
  const read = (file) => {
    try {
      return JSON.parse(readFileSync(file, "utf8"));
    } catch (error) {
      console.error(`can't read ${file} (${error instanceof Error ? error.message : String(error)})`);
      process.exit(1);
    }
  };
  const problems = [];
  const acceptance = {};
  const calibration = {};
  for (const [definition, file] of Object.entries(ACCEPTANCE_SETS)) {
    acceptance[definition] = read(file);
    if (acceptance[definition].definition !== definition) problems.push(`vocabulary: ${file} names ${String(acceptance[definition].definition)}, not ${definition}`);
    problems.push(...setProblems(acceptance[definition], file, PLANNED_COUNTS.acceptance[definition]));
  }
  for (const [definition, file] of Object.entries(CALIBRATION_SETS)) {
    calibration[definition] = read(file);
    if (calibration[definition].definition !== definition) problems.push(`vocabulary: ${file} names ${String(calibration[definition].definition)}, not ${definition}`);
    problems.push(...setProblems(calibration[definition], file, PLANNED_COUNTS.calibration[definition]));
  }
  const apart = apartProblems(Object.values(calibration), Object.values(acceptance));
  problems.push(...apart.problems);
  for (const [label, sets] of [["acceptance", acceptance], ["calibration", calibration]]) {
    for (const [definition, set] of Object.entries(sets)) {
      const counts = {};
      for (const c of set.cases ?? []) counts[c.class] = (counts[c.class] ?? 0) + 1;
      console.log(`${label} ${definition}: ${set.cases?.length ?? 0} cases (${Object.entries(counts).map(([k, n]) => `${k} ${n}`).join(", ")})`);
    }
  }
  console.log(`closest calibration note: Jaccard ${apart.closest.j.toFixed(2)} (${apart.closest.calibration} to ${apart.closest.acceptance}); the limit is ${CLOSENESS_LIMIT}`);
  if (problems.length) {
    console.error(problems.map((p) => `PROBLEM ${p}`).join("\n"));
    console.error(`consolidation sets: ${problems.length} problem(s)`);
    process.exit(1);
  }
  console.log("consolidation sets: ok");
}

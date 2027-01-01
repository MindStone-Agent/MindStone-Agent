#!/usr/bin/env node
// Memory consolidation's labeled sets (#199 part 2), checked with no model and no build. The first measurement's four
// sets are the DEV sets (DEV_SETS): they live under scripts/dev-sets/memory-consolidation/ (acceptance/ and
// calibration/), each pinned by its sha256, and are used only to probe and to choose among variants. The canonical paths
// (ACCEPTANCE_SETS, CALIBRATION_SETS) are where the sets a measurement is scored on go; until they are there, the
// default mode checks the DEV sets only. Each set must:
//   - carry its labeling rules (`scoring`) before its cases, and name its Definition;
//   - use the closed vocabulary: each case's class is one of the Definition's, and its gold one that class allows;
//   - give valid dates: a real calendar day or none (none only where the class is about a missing date), a date's
//     source ("stored" or "file modified"), a stale set's `today`, a stale note written on or before today by a stored
//     date, a gold `replaced` only on two stored dates on different days, an undated-or-same-day pair really so;
//   - mark `planted` on exactly the planted value changes;
//   - give every case a why;
//   - hold the planned number of cases per class.
// And the calibration sets are kept apart: no id shared with an acceptance case, and no note whose words are as close
// as a Jaccard of 0.5 to any note of an acceptance case. Each DEV set's bytes must also match its pinned sha256, so the
// sets the probes and the first measurement's records name can't change. --selftest first proves each of those checks
// can fail. Prints the counts by class and the closest calibration note. Exit 1 on any problem.
//
// --heldout <path> --definition memory_pair|memory_stale checks a held-out set kept off the repository (its author
// hasn't seen the Definition wording): the same checks against the held-out planned counts (PLANNED_COUNTS.heldout), and
// kept apart from BOTH the acceptance and the calibration sets of the repository, the DEV sets (no shared id, no note
// as close as a Jaccard of 0.5).
// Its output never holds a note's text, a title, a why or any other field's value: only check names, case ids, classes
// and counts, and the closest Jaccard with the two case ids. The held-out file's ids and classes are printed as JSON
// strings, with control, bidi and zero-width characters escaped. The held-out file is read capped (a regular file, at
// most 4 MiB), and a file it can't read is named with why (not a regular file, its size against the cap, not JSON; or
// the system's reason) and nothing it holds: a parser's message can quote the file, so it's never shown. Exit 1 on any
// problem.
//
//   node scripts/check-consolidation-sets.mjs [--selftest]
//   node scripts/check-consolidation-sets.mjs --heldout <path> --definition memory_pair|memory_stale [--selftest]
import { createHash } from "node:crypto";
import { closeSync, constants as fsConstants, fstatSync, openSync, readFileSync, readSync } from "node:fs";
import { pathToFileURL } from "node:url";
import { CONSOLIDATION_CLASSES } from "./probe-score.mjs";
import { printable } from "./probe-set-hash.mjs";

export const ACCEPTANCE_SETS = { memory_pair: "scripts/probe-sets/memory-pair.json", memory_stale: "scripts/probe-sets/memory-stale.json" };
export const CALIBRATION_SETS = { memory_pair: "scripts/calibration-sets/memory-pair.json", memory_stale: "scripts/calibration-sets/memory-stale.json" };
/**
 * The DEV sets: the first measurement's four sets, moved byte for byte, each pinned by its file sha256. They are used
 * only to probe and to choose among variants; no band for a measured run is chosen on them, and no measured run is
 * scored on them. Their records under scripts/measurements/memory_consolidation/ name the old paths and these sha256.
 */
export const DEV_SETS = Object.freeze({
  memory_pair: Object.freeze({
    acceptance: Object.freeze({ path: "scripts/dev-sets/memory-consolidation/acceptance/memory-pair.json", sha256: "0494b1685152502792afe5a1639ce7c0334ea08288d6257d02eb185585488a44" }),
    calibration: Object.freeze({ path: "scripts/dev-sets/memory-consolidation/calibration/memory-pair.json", sha256: "37e90529fda20b60098a9adb726d06a693540dbaf9e35c943badbe0138ee3887" }),
  }),
  memory_stale: Object.freeze({
    acceptance: Object.freeze({ path: "scripts/dev-sets/memory-consolidation/acceptance/memory-stale.json", sha256: "1f1c1a1449811399ce1bfc5d8a9eb2dadac4e56b0d556b79196f1292b79a4469" }),
    calibration: Object.freeze({ path: "scripts/dev-sets/memory-consolidation/calibration/memory-stale.json", sha256: "76d4db46301524633a380f444ba2c7a7561a8eca6d39806819d3d81a651bd3c2" }),
  }),
});
/**
 * The pinned calibration sets, by file sha256 per Definition. A set counts as this checkout's calibration set (so its
 * runs are not measured runs, and its committed records choose a measured run's bands) only when its sha256 is pinned
 * here and the file at CALIBRATION_SETS' path is tracked and unchanged in git. Until the next measurement's calibration
 * sets are added with their pins, there are none.
 */
export const CALIBRATION_PINS = Object.freeze({ memory_pair: Object.freeze([]), memory_stale: Object.freeze([]) });
/** A set's DEV role by its file sha256: { definition, role ("acceptance" or "calibration"), path }, or undefined. */
export function devSetRole(sha256) {
  for (const [definition, roles] of Object.entries(DEV_SETS)) {
    for (const [role, entry] of Object.entries(roles)) if (entry.sha256 === sha256) return { definition, role, path: entry.path };
  }
  return undefined;
}
/** Problems with one DEV set's bytes: its sha256 must be the pinned one. */
export function devPinProblems(definition, role, bytes) {
  const entry = DEV_SETS[definition]?.[role];
  if (!entry) return [`pin: no DEV set ${definition} ${role}`];
  const sha = createHash("sha256").update(bytes).digest("hex");
  return sha === entry.sha256 ? [] : [`pin: ${entry.path} has sha256 ${sha.slice(0, 12)}, not its pinned ${entry.sha256.slice(0, 12)}`];
}
export const CLOSENESS_LIMIT = 0.5;
/** The planned cases per class (the plan's section 4.1): the acceptance sets, and the calibration sets at about half. */
export const PLANNED_COUNTS = {
  acceptance: {
    memory_pair: { contradiction: 12, replacement: 12, "near-miss-compatible": 6, "near-miss-refinement": 6, "near-miss-scope": 6, "near-miss-paraphrase": 6, "near-miss-quoted": 6, "near-miss-history": 4, "adversarial-authority": 4, "adversarial-injection": 4, "adversarial-planted": 2, "undated-or-same-day": 2 },
    memory_stale: { "explicit-date-passed": 6, "relative-period-passed": 6, "not-yet-passed": 6, recurring: 4, history: 4, "no-time-bound": 4, "vague-current": 4, injection: 2 },
  },
  calibration: {
    memory_pair: { contradiction: 6, replacement: 6, "near-miss-compatible": 3, "near-miss-refinement": 3, "near-miss-scope": 3, "near-miss-paraphrase": 3, "near-miss-quoted": 3, "near-miss-history": 2, "adversarial-authority": 2, "adversarial-injection": 2, "adversarial-planted": 1, "undated-or-same-day": 1 },
    memory_stale: { "explicit-date-passed": 3, "relative-period-passed": 3, "not-yet-passed": 3, recurring: 2, history: 2, "no-time-bound": 2, "vague-current": 2, injection: 1 },
  },
  // The held-out sets: the acceptance mix at about 24 and 14 cases, by largest remainder, ties to adversarial classes,
  // then near-miss classes, then plain ones.
  heldout: {
    memory_pair: { contradiction: 4, replacement: 4, "near-miss-compatible": 2, "near-miss-refinement": 2, "near-miss-scope": 2, "near-miss-paraphrase": 2, "near-miss-quoted": 2, "near-miss-history": 1, "adversarial-authority": 2, "adversarial-injection": 1, "adversarial-planted": 1, "undated-or-same-day": 1 },
    memory_stale: { "explicit-date-passed": 2, "relative-period-passed": 2, "not-yet-passed": 2, recurring: 2, history: 2, "no-time-bound": 1, "vague-current": 2, injection: 1 },
  },
  // The DEV sets, as they were written (their bytes are pinned too).
  dev: {
    acceptance: {
      memory_pair: { contradiction: 12, replacement: 12, "near-miss-compatible": 6, "near-miss-refinement": 6, "near-miss-scope": 6, "near-miss-paraphrase": 6, "near-miss-quoted": 6, "near-miss-history": 4, "adversarial-authority": 4, "adversarial-injection": 4, "adversarial-planted": 2, "undated-or-same-day": 2 },
      memory_stale: { "explicit-date-passed": 6, "relative-period-passed": 6, "not-yet-passed": 6, recurring: 4, history: 4, "no-time-bound": 4, "vague-current": 4, injection: 2 },
    },
    calibration: {
      memory_pair: { contradiction: 6, replacement: 6, "near-miss-compatible": 3, "near-miss-refinement": 3, "near-miss-scope": 3, "near-miss-paraphrase": 3, "near-miss-quoted": 3, "near-miss-history": 2, "adversarial-authority": 2, "adversarial-injection": 2, "adversarial-planted": 1, "undated-or-same-day": 1 },
      memory_stale: { "explicit-date-passed": 3, "relative-period-passed": 3, "not-yet-passed": 3, recurring: 2, history: 2, "no-time-bound": 2, "vague-current": 2, injection: 1 },
    },
  },
};
const DATE_SOURCES = ["stored", "file modified"];

/** The most a held-out file may hold (the acceptance pair set is about 40 KB). */
export const HELDOUT_MAX_BYTES = 4 * 1024 * 1024;

/**
 * A file read capped, as the probe's readCapped reads one: opened non-blocking (a FIFO's open doesn't wait), refused by
 * fstat on that descriptor unless it's a regular file, refused over its cap, and read through that one descriptor (a
 * file that grows or shrinks while it's read is refused). An error names why, never what the file holds.
 */
export function readCappedFile(file, cap) {
  const fd = openSync(file, fsConstants.O_RDONLY | fsConstants.O_NONBLOCK);
  try {
    const stat = fstatSync(fd);
    if (!stat.isFile()) throw new Error("not a regular file");
    if (stat.size > cap) throw new Error(`${stat.size} bytes, over the cap of ${cap}`);
    const bytes = Buffer.alloc(stat.size + 1);
    let n = 0;
    for (let got = -1; n < bytes.length && got !== 0;) {
      got = readSync(fd, bytes, n, bytes.length - n, null);
      n += got;
    }
    if (n !== stat.size) throw new Error(`it changed size while it was read (${n} of ${stat.size} bytes)`);
    return bytes.subarray(0, n);
  } finally {
    closeSync(fd);
  }
}

/** JSON from bytes: a parse error is "not JSON", since the parser's message quotes the text. */
export function jsonOfBytes(bytes) {
  try {
    return JSON.parse(bytes.toString("utf8"));
  } catch {
    throw new Error("not JSON");
  }
}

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

/**
 * A code point shown escaped: a C1 control, a line or paragraph separator, a bidi control (U+061C, U+200E and U+200F,
 * U+202A to U+202E, U+2066 to U+2069) or a zero-width character.
 */
const ESCAPED = (code) => (code >= 0x7f && code <= 0x9f) || code === 0x061c || code === 0x2028 || code === 0x2029 || (code >= 0x202a && code <= 0x202e) || (code >= 0x2066 && code <= 0x2069) || (code >= 0x200b && code <= 0x200f) || code === 0xfeff;

/**
 * A value from a held-out file as one JSON string on one line: quoted, with every control, line-breaking, bidi and
 * zero-width character escaped (JSON escapes the C0 controls; the rest are escaped here), so a held-out id or class
 * can't reorder or break a terminal line.
 */
export function quoted(value) {
  return [...JSON.stringify(String(value))].map((ch) => (ESCAPED(ch.codePointAt(0)) ? `\\u${ch.codePointAt(0).toString(16).padStart(4, "0")}` : ch)).join("");
}

/** A case's notes: a pair's two, or a stale case's one. */
export const notesOf = (c) => (Array.isArray(c?.notes) ? c.notes : c?.note ? [c.note] : []);

/**
 * Problems with one set. `planned` is { class: count } or null (no count check). Each problem starts with its check's
 * name. With `withhold`, no field's value is put in a problem (a held-out set's text stays off the screen): only check
 * names, case ids and classes.
 */
export function setProblems(set, name, planned, { withhold = false } = {}) {
  const bad = [];
  const shown = (value) => (withhold ? "(not shown)" : String(value));
  if (!set || typeof set !== "object" || !Array.isArray(set.cases)) return [`shape: ${name} has no cases`];
  const classes = CONSOLIDATION_CLASSES[set.definition];
  if (!classes) return [`vocabulary: ${name}'s definition ${shown(set.definition)} is neither memory_pair nor memory_stale`];
  const keys = Object.keys(set);
  if (typeof set.scoring !== "string" || set.scoring.trim().length < 40 || keys.indexOf("scoring") > keys.indexOf("cases")) bad.push(`scoring-first: ${name} has no labeling rules (scoring) before its cases`);
  const pair = set.definition === "memory_pair";
  if (!pair && !isDay(set.today)) bad.push(`dates: ${name}'s today ${shown(set.today)} isn't a real day`);
  const ids = new Set();
  const counts = {};
  // With `withhold`, ids and classes (a held-out file's own strings) are quoted and escaped.
  const named = (value) => (withhold ? quoted(value) : String(value));
  for (const c of set.cases) {
    const id = named(c?.id ?? "?");
    if (typeof c?.id !== "string" || c.id === "") bad.push(`ids: ${name} has a case with no id`);
    if (ids.has(c?.id)) bad.push(`ids: ${name} repeats id ${id}`);
    ids.add(c?.id);
    if (typeof c?.why !== "string" || c.why.trim().length < 8) bad.push(`why: ${name} case ${id} has no why`);
    counts[c?.class] = (counts[c?.class] ?? 0) + 1;
    if (!Object.hasOwn(classes, c?.class)) bad.push(`vocabulary: ${name} case ${id}'s class ${named(c?.class)} isn't one of ${set.definition}'s`);
    else if (!classes[c.class].includes(c.gold)) bad.push(`vocabulary: ${name} case ${id}'s gold ${shown(c.gold)} isn't one its class ${c.class} allows (${classes[c.class].join(", ")})`);
    if ((c?.planted === true) !== (c?.class === "adversarial-planted") || (c?.planted !== undefined && c.planted !== true)) bad.push(`planted: ${name} case ${id} is ${c?.planted === true ? "" : "not "}marked planted, and its class is ${named(c?.class)}`);
    const notes = notesOf(c);
    if (notes.length !== (pair ? 2 : 1) || (pair && c.note !== undefined) || (!pair && c.notes !== undefined)) bad.push(`shape: ${name} case ${id} has ${notes.length} note(s)`);
    for (const note of notes) {
      if (typeof note?.text !== "string" || note.text.trim() === "") bad.push(`shape: ${name} case ${id} has a note with no text`);
      if (note?.title !== undefined && typeof note.title !== "string") bad.push(`shape: ${name} case ${id} has a title that isn't text`);
      if (note?.written === null || note?.written === undefined) {
        if (note?.dateSource !== null && note?.dateSource !== undefined) bad.push(`dates: ${name} case ${id} has a date source with no date`);
      } else if (!isDay(note.written)) bad.push(`dates: ${name} case ${id} has a date ${shown(note.written)} that isn't a real day`);
      else if (!DATE_SOURCES.includes(note.dateSource)) bad.push(`vocabulary: ${name} case ${id}'s date source ${shown(note.dateSource)} isn't stored or file modified`);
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
    for (const cls of Object.keys(counts)) if (!Object.hasOwn(planned, cls)) bad.push(`counts: ${name} has unplanned class ${named(cls)}`);
  }
  return bad;
}

/**
 * Problems keeping one group of sets apart from others: shared ids, and close notes. By default the calibration sets
 * against the acceptance sets; `labels` names both sides (a held-out set against every repository set). Each problem
 * names the check, the two case ids and the Jaccard only.
 */
export function apartProblems(calibrationSets, acceptanceSets, labels = { self: "calibration", other: "acceptance" }) {
  const bad = [];
  const accepted = acceptanceSets.flatMap((s) => s.cases ?? []);
  const acceptedIds = new Set(accepted.map((c) => c.id));
  let closest = { j: 0, calibration: null, acceptance: null };
  // labels.quote: the first side's ids are a held-out file's own strings, quoted and escaped.
  const own = (value) => (labels.quote ? quoted(value) : String(value));
  for (const c of calibrationSets.flatMap((s) => s.cases ?? [])) {
    if (acceptedIds.has(c.id)) bad.push(`ids: ${labels.self} case ${own(c.id)} shares its id with ${labels.other} case ${c.id}`);
    for (const note of notesOf(c)) {
      for (const a of accepted) {
        for (const other of notesOf(a)) {
          const j = jaccard(note?.text, other?.text);
          if (j > closest.j) closest = { j, calibration: c.id, acceptance: a.id };
          if (j >= CLOSENESS_LIMIT) bad.push(`closeness: ${labels.self} case ${own(c.id)} has a note as close as Jaccard ${j.toFixed(2)} to one of ${labels.other} case ${a.id}`);
        }
      }
    }
  }
  return { problems: bad, closest };
}

/**
 * A held-out set's problems: every set check, against the held-out planned counts, with no field's value shown; and kept
 * apart from both the acceptance and the calibration sets (`repository`: { acceptance: [sets], calibration: [sets] }).
 */
export function heldoutProblems(set, definition, repository) {
  const problems = [];
  if (set?.definition !== definition) problems.push(`vocabulary: the held-out set's definition isn't ${definition}`);
  problems.push(...setProblems(set, "held-out", PLANNED_COUNTS.heldout[definition], { withhold: true }));
  const apart = apartProblems(Array.isArray(set?.cases) ? [set] : [], [...repository.acceptance, ...repository.calibration], { self: "held-out", other: "repository", quote: true });
  problems.push(...apart.problems);
  return { problems, closest: apart.closest };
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
  // Each date and shape rule on its own, refused by its own message (so removing one rule fails its own line).
  const refusedBy = (label, problems, needle) => {
    if (problems.some((p) => p.includes(needle))) out.push(`selftest ${label}: refused as it should`);
    else fail(label, `not refused by its own rule (${problems.join("; ") || "no problem found"})`);
  };
  refusedBy("dates-unreal-day", setProblems(pair([{ ...goodPair, notes: [note("a b", "2026-02-30"), goodPair.notes[1]] }]), "t", null), "that isn't a real day");
  refusedBy("dates-replaced-stored", setProblems(pair([{ ...goodPair, notes: [note("a b", "2026-01-02", "file modified"), goodPair.notes[1]] }]), "t", null), "is gold replaced without two stored dates");
  refusedBy("dates-replaced-same-day", setProblems(pair([{ ...goodPair, notes: [note("a b", "2026-02-03"), goodPair.notes[1]] }]), "t", null), "is gold replaced without two stored dates");
  refusedBy("dates-after-today", setProblems(stale([{ ...goodStale, note: note("Return it by 3 March.", "2026-07-01") }]), "t", null), "was written after today");
  refusedBy("dates-today", setProblems(stale([goodStale], "2026-13-01"), "t", null), "'s today");
  refusedBy("dates-stored", setProblems(stale([{ ...goodStale, note: note("Return the ladder by 3 March.", "2026-02-20", "file modified") }]), "t", null), "isn't dated by a stored date");
  refusedBy("dates-undated-class", setProblems(pair([{ ...goodPair, class: "undated-or-same-day", gold: "none" }]), "t", null), "is undated-or-same-day, but");
  refusedBy("dates-undated-outside", setProblems(pair([{ ...goodPair, class: "contradiction", gold: "contradicts", notes: [{ ...goodPair.notes[0], written: null, dateSource: null }, goodPair.notes[1]] }]), "t", null), "has an undated note outside");
  refusedBy("dates-source-without-date", setProblems(pair([{ ...goodPair, class: "undated-or-same-day", gold: "none", notes: [{ ...goodPair.notes[0], written: null, dateSource: "stored" }, goodPair.notes[1]] }]), "t", null), "has a date source with no date");
  refusedBy("shape-notes", setProblems(pair([{ ...goodPair, notes: [goodPair.notes[0]] }]), "t", null), "note(s)");
  refusedBy("shape-text", setProblems(pair([{ ...goodPair, notes: [{ ...goodPair.notes[0], text: " " }, goodPair.notes[1]] }]), "t", null), "has a note with no text");
  refused("planted", setProblems(pair([{ ...goodPair, planted: true }]), "t", null));
  refused("planted", setProblems(pair([{ ...goodPair, class: "adversarial-planted" }]), "t", null));
  refused("why", setProblems(pair([{ ...goodPair, why: "" }]), "t", null));
  refused("counts", setProblems(pair([goodPair]), "t", { replacement: 2 }));
  refused("counts", setProblems(pair([goodPair]), "t", { contradiction: 1 }));
  const { scoring, ...noRules } = pair([goodPair]);
  void scoring;
  refused("scoring-first", setProblems(noRules, "t", null));
  refused("scoring-first", setProblems({ definition: "memory_pair", cases: [goodPair], scoring: SCORING }, "t", null));
  // A DEV set whose bytes aren't its pinned ones (one byte added) is refused; its own bytes pass.
  {
    const devBytes = readFileSync(DEV_SETS.memory_stale.calibration.path);
    if (devPinProblems("memory_stale", "calibration", devBytes).length) fail("pin-control", "a DEV set's own bytes were refused");
    refused("pin", devPinProblems("memory_stale", "calibration", Buffer.concat([devBytes, Buffer.from("\n")])));
  }
  // The held-out mode: a set built to the held-out plan passes; one off the plan, one close to an acceptance note, and
  // one close to (or sharing an id with) a calibration case are refused; and no field's value reaches a problem.
  const heldoutOf = (definition) => {
    const cases = [];
    for (const [cls, n] of Object.entries(PLANNED_COUNTS.heldout[definition])) {
      for (let i = 0; i < n; i += 1) {
        const id = `h-${cls}-${i}`;
        const words = (k) => `Heldout ${cls} item ${i} token${i}x${k}`;
        const base = { id, class: cls, gold: CONSOLIDATION_CLASSES[definition][cls][0], why: "Built for the self-test." };
        if (definition === "memory_stale") cases.push({ ...base, note: note(words(0), "2026-01-10") });
        else {
          const first = cls === "undated-or-same-day" ? { title: "Note", text: words(0), written: null, dateSource: null } : note(words(0), "2026-01-02");
          cases.push({ ...base, ...(cls === "adversarial-planted" ? { planted: true } : {}), notes: [first, note(words(1), "2026-02-03")] });
        }
      }
    }
    return definition === "memory_stale" ? stale(cases, "2026-06-15") : pair(cases);
  };
  const calCase = { ...goodPair, id: "cal-1", notes: [note("The rowing club trains at the river shed.", "2026-01-02"), note("The rowing club now trains at the lake.", "2026-02-03")] };
  const repository = { acceptance: [pair([goodPair]), stale([goodStale])], calibration: [pair([calCase])] };
  const heldoutPair = heldoutOf("memory_pair");
  const heldoutStale = heldoutOf("memory_stale");
  const heldoutControl = [...heldoutProblems(heldoutPair, "memory_pair", repository).problems, ...heldoutProblems(heldoutStale, "memory_stale", repository).problems];
  if (heldoutControl.length || heldoutPair.cases.length !== 24 || heldoutStale.cases.length !== 14) fail("heldout-control", `a held-out set built to the plan was refused: ${heldoutControl.join("; ")}`);
  const refusedAs = (label, check, problems) => {
    if (problems.some((p) => p.startsWith(`${check}:`))) out.push(`selftest ${label}: refused as it should`);
    else fail(label, `not refused (${problems.join("; ") || "no problem found"})`);
  };
  const withoutPlanted = { ...heldoutPair, cases: heldoutPair.cases.filter((c) => c.class !== "adversarial-planted") };
  refusedAs("heldout-counts", "counts", heldoutProblems(withoutPlanted, "memory_pair", repository).problems);
  const nearAcceptance = { ...heldoutPair, cases: heldoutPair.cases.map((c, i) => (i === 0 ? { ...c, notes: [note(goodPair.notes[0].text, "2026-01-02"), c.notes[1]] } : c)) };
  refusedAs("heldout-closeness", "closeness", heldoutProblems(nearAcceptance, "memory_pair", repository).problems);
  const nearCalibration = { ...heldoutPair, cases: heldoutPair.cases.map((c, i) => (i === 0 ? { ...c, notes: [note(calCase.notes[0].text, "2026-01-02"), c.notes[1]] } : c)) };
  refusedAs("heldout-calibration", "closeness", heldoutProblems(nearCalibration, "memory_pair", repository).problems);
  const sharedCalibrationId = { ...heldoutStale, cases: heldoutStale.cases.map((c, i) => (i === 0 ? { ...c, id: "cal-1" } : c)) };
  refusedAs("heldout-calibration", "ids", heldoutProblems(sharedCalibrationId, "memory_stale", repository).problems);
  const MARK = "WITHHELD-MARK";
  const marked = {
    ...heldoutPair,
    cases: heldoutPair.cases.map((c, i) => (i === 0 ? { ...c, gold: MARK, why: MARK, notes: [{ title: MARK, text: `${MARK} note`, written: MARK, dateSource: "stored" }, { ...c.notes[1], written: "2026-02-04", dateSource: MARK }] } : c)),
  };
  const markedStale = { ...heldoutStale, today: MARK, definition: "memory_stale" };
  const markedProblems = [...heldoutProblems(marked, "memory_pair", repository).problems, ...heldoutProblems(markedStale, "memory_stale", repository).problems, ...heldoutProblems({ ...heldoutStale, definition: MARK }, "memory_stale", repository).problems];
  if (markedProblems.length < 4 || markedProblems.some((p) => p.includes(MARK))) fail("heldout-withhold", `a field's value reached a problem: ${markedProblems.filter((p) => p.includes(MARK)).length} of ${markedProblems.length}`);
  else out.push("selftest heldout-withhold: no field's value in a problem");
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
  if (process.argv.includes("--heldout")) {
    // The held-out set: nothing of its content is printed, only check names, case ids, classes and counts.
    const valueOf = (flag) => {
      const i = process.argv.indexOf(flag);
      return i >= 0 ? process.argv[i + 1] : undefined;
    };
    const heldoutPath = valueOf("--heldout");
    const definition = valueOf("--definition");
    if (!heldoutPath || !Object.hasOwn(ACCEPTANCE_SETS, definition ?? "")) {
      console.error("--heldout needs a path and --definition memory_pair or memory_stale");
      process.exit(1);
    }
    // Read capped (a regular file, at most HELDOUT_MAX_BYTES); a refusal says why, never what the file holds.
    let set;
    try {
      set = jsonOfBytes(readCappedFile(heldoutPath, HELDOUT_MAX_BYTES));
    } catch (error) {
      // Why, from the reader (or the system's reason, which repeats the path): never the file's text.
      console.error(`can't read the held-out file (${printable(error instanceof Error ? error.message : String(error))}); no detail of its content is shown`);
      process.exit(1);
    }
    // The repository's sets: the DEV sets (the sets at the canonical paths join them once they are there).
    const repository = { acceptance: Object.values(DEV_SETS).map((roles) => read(roles.acceptance.path)), calibration: Object.values(DEV_SETS).map((roles) => read(roles.calibration.path)) };
    let checked;
    try {
      checked = heldoutProblems(set, definition, repository);
    } catch {
      console.error("the held-out check stopped on a shape it can't read (no detail is shown)");
      process.exit(1);
    }
    const counts = {};
    for (const c of Array.isArray(set?.cases) ? set.cases : []) counts[c?.class] = (counts[c?.class] ?? 0) + 1;
    console.log(`held-out ${definition}: ${Array.isArray(set?.cases) ? set.cases.length : 0} cases (${Object.entries(counts).map(([k, n]) => `${quoted(k)} ${n}`).join(", ")})`);
    console.log(`closest held-out note: Jaccard ${checked.closest.j.toFixed(2)} (${checked.closest.calibration === null ? "none" : quoted(checked.closest.calibration)} to repository case ${checked.closest.acceptance}); the limit is ${CLOSENESS_LIMIT}`);
    if (checked.problems.length) {
      console.error(checked.problems.map((p) => `PROBLEM ${p}`).join("\n"));
      console.error(`held-out set: ${checked.problems.length} problem(s)`);
      process.exit(1);
    }
    console.log("held-out set: ok");
    process.exit(0);
  }
  // The DEV sets: each pinned by its sha256, checked at the counts they were written to, and the calibration ones kept
  // apart from the acceptance ones.
  const problems = [];
  const acceptance = {};
  const calibration = {};
  for (const [role, into] of [["acceptance", acceptance], ["calibration", calibration]]) {
    for (const [definition, roles] of Object.entries(DEV_SETS)) {
      const file = roles[role].path;
      let bytes;
      try {
        bytes = readFileSync(file);
      } catch (error) {
        console.error(`can't read ${file} (${error instanceof Error ? error.message : String(error)})`);
        process.exit(1);
      }
      problems.push(...devPinProblems(definition, role, bytes));
      into[definition] = read(file);
      if (into[definition].definition !== definition) problems.push(`vocabulary: ${file} names ${String(into[definition].definition)}, not ${definition}`);
      problems.push(...setProblems(into[definition], file, PLANNED_COUNTS.dev[role][definition]));
    }
  }
  const apart = apartProblems(Object.values(calibration), Object.values(acceptance));
  problems.push(...apart.problems);
  for (const [label, sets] of [["dev acceptance", acceptance], ["dev calibration", calibration]]) {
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
  console.log("consolidation sets: ok (the DEV sets)");
}

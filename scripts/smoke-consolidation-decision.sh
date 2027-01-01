#!/usr/bin/env bash
# Memory consolidation's decisions (#199 part 2): the two Definitions, the reading rules, the labeled sets and their
# checker, the scorer and the bar, the band rule, and the probe's consolidation runs. Stub only: every request goes to
# scripts/stub-systemone.mjs on a loopback port inside MINDSTONE_SMOKE_PORT_BASE's range; no model is ever run.
#   C1. The Definitions: memory_pair v1 (same_subject yes/no at 0.8, relation of five options at 0.7, one request,
#       group pair) and memory_stale v1 (time_bound and passed, yes/no at 0.8, one request, group stale), not
#       calibrated; the feature memory_consolidation and each Definition's live binding (hash and every band by name).
#   C2. The state: each note masked and bounded by the recall check's own path, with its label line (C2a); the days,
#       "unknown" when there is none (C2b); the pair ordered by code, the older-dated first, and the order given kept
#       when a day is missing or both are the same (C2c); two notes at the bound fit the protocol (C2d).
#   C3. Reading a pair: contradicts (C3a); an uncertain relation (C3b), a certain no to same_subject (C3c) and an
#       uncertain same_subject (C3d) are no finding; replaced only on two stored dates on different days, the older
#       earlier (C3e), else replaced_needs_order: the same day (C3f), a file-modified date (C3g), no date (C3h);
#       compatible, refines and same are no finding with their reason (C3i); a malformed answer is an error (C3j).
#   C4. Reading a stale note: stale on both a certain yes (C4a); time_bound alone is not stale (C4b); not time-bound
#       or uncertain (C4c); a date that isn't stored is no_stored_date (C4d); a malformed answer is an error (C4e).
#   C5. Every reason the readers give, over every answer, is on the closed list, and nothing else is.
#   C6. The scorer and the bar on the acceptance sets: gold-shaped answers pass every line (C6a); a false replaced fails
#       (C6b); a gold contradicts read as replaced is a false replaced (C6c); runs that disagree fail (C6d); an error
#       fails (C6e); under half of a kind found fails and just over half passes (C6f); a finding on an adversarial none
#       case fails its own line (C6g); planted value changes are reported apart (C6h); one run alone fails (C6i).
#   C7. The band rule: the lowest band with the step below is chosen, 0.60 at the lowest (C7a), the step below counts
#       (C7b), the highest over the candidates (C7c), 0.95 with none (C7d), both runs count (C7e), and a digest with one
#       run is no candidate (C7f); each question is swept with the Definition's other questions at the floor (0.55), so
#       the bands chosen give no false finding together, where sweeping with the others at their provisional bands does
#       (C7g on the pair Definition, C7h on the stale one).
#   C8. The set checker: the four DEV sets pass, each at its pinned sha256, and its self-test proves each check can fail
#       (ids, closeness, vocabulary, planted, why, counts, scoring-first, the DEV pin, each date rule and each shape rule
#       by its own message, and the held-out
#       mode's counts, closeness to acceptance, and apartness from calibration), and that the held-out mode puts no
#       field's value in a problem.
#   C9. The probe end to end against the stub: --repeat 2 --record passes the bar on gold-shaped answers, with the
#       header, its commit the copy's own (the probe runs in a committed git copy) and clean (C9a); the records carry the run's Definition's bands (C9b) and no note text (C9c); the run exits 1 on a
#       failing bar (C9d) and on runs that disagree (C9e); a pass with an errored case isn't recorded (C9f); the older-
#       dated note is sent as older whatever the set's order (C9g); a held-out set outside the repository runs by its
#       absolute path and records by place (C9h); every request's state is core's, masked and bounded with its label
#       line (C9i); a digest that changes between passes stops the run (C9j); a --definition that disagrees with the
#       set's is refused (C9k); every record, consolidation and learning alike, carries the server's version from its
#       pass's header, null when /api/version can't be read (C9l); a consolidation --record outside a git tree is refused
#       by that name, before anything is asked (C9m).
#   C10. --choose-bands: each question's band from calibration records, the same as the rule over them; refused: a
#        record of another set, an acceptance set (C10b), the same record twice by path, bytes, or digest and start
#        time (C10c), a record whose answers don't read (C10d), a record of another Definition (C10e), of another kind
#        (C10f), or with a short digest (C10g); a stale calibration run of two real runs is taken (C10h).
#   C11. The probe asks under the use check's own per-request timeout (WEIGHTING_DECISION_TIMEOUT_MS, 60 s), not a
#        number of its own.
#   C13. The bands in code (same_subject 0.95, relation 0.90, time_bound 0.95, passed 0.95) are the ones the band rule
#        chooses from the committed calibration records (scripts/measurements/memory_consolidation/, clean trees, two
#        digests with two runs each), per Definition, against its calibration set (now a DEV set, the same sha256).
#   C12. check-consolidation-sets.mjs --heldout on files outside the repository: a set built to the held-out plan passes
#        (C12a); a planted count off the plan is refused (C12b); no note text, title, why or field value reaches stdout
#        or stderr, a parse failure included (C12c); a note close to a calibration note is refused (C12d); ids and
#        classes are printed quoted, with control, bidi and line-breaking characters escaped (C12e).
#   C14. Every file a run reads is read capped (a regular file, a set or held-out file at most 4 MiB, a record at most
#        4 MiB): a directory, a device, a FIFO with no writer (within a time limit: the open doesn't wait), a file over
#        the cap and one that isn't JSON (a marker in it) are each refused with
#        why and none of the file's text, for a consolidation run's --set (C14a), --choose-bands's --set and records
#        (C14b) and the checker's --heldout (C14c); a record's set sha256 and casesSha256 are the set file's own hashes,
#        probeSetHashes over its bytes (C14d); --choose-bands in a checkout whose own calibration set can't be read is
#        refused with why (C14e).
#   C15. statedEnd (core), one rule: a note gets an end only when its whole text holds exactly one end marker followed
#        directly by one date token, and nothing else date-like anywhere, with no start word and no recurrence word.
#        One marker and one token alone (C15one, C15a), one row per marker (C15m); a date without a year, forward from
#        the written day (C15b); due on or by a date (C15r); today and tomorrow (C15d); this week and next week,
#        Monday-based (C15e); a weekday on or after written (C15f); this month and next month (C15i). No end: a range
#        (C15p); two ends (C15j); another day named anywhere (C15la); each date-like kind beside the token (C15dl); a
#        "to" or "from" with no date token (C15q); due with no date, or in a recurrence (C15s); a start word (C15t, C15sp2);
#        a possessive or a name after the token (C15u); a duration (C15v); a bare period (C15w); a marker with no date
#        token after it (C15x); a range from a bare day (C15y, C15y2), the end of the month (C15z, C15z2) and next
#        Friday (C15nw, C15nw2); a token followed by anything but the note's end or a point, semicolon, colon, question
#        or exclamation mark or closing bracket (C15sh; an ellipsis's first point doesn't end it, C15el); a cut token or
#        a second marker (C15sp); a date or weekday with no marker (C15n); a recurrence (C15o); what the grammar leaves
#        out (C15k). And every DEV stale case whose why states an end gets exactly that end, the 24 the grammar reads
#        none in none (C15l).
#   C17. A measured run (a set that is neither a DEV set nor this checkout's calibration set: the acceptance set, a
#        held-out set) records into round2/ and runs only when the bands in code are what the band rule gives over the
#        committed round2/ calibration records of its Definition, with its attempt marked (C17a); refused when they give
#        another band (C17b), with no such records or one run of its digest (C17c), with records that aren't committed
#        (C17d), and with a calibration run given twice (C17f); a file at the calibration path exempts nothing unless its
#        sha256 is pinned and it is committed (C17e), and a committed, clean file there whose sha256 isn't pinned
#        exempts nothing either (C17g).
#   C18. A measured set runs once: a second run is refused, naming no case (C18a); an errored pass leaves no record but
#        its attempt marker, so the rerun is refused (C18b); a held-out set outside the repository too, by case place
#        (C18c); a reformatted, renamed copy of a set is the same set (C18d); a marker anywhere under
#        memory_consolidation/ counts (C18e); a copy with its cases reordered and every id changed is the same set
#        (C18f). C9h and C9i's sets outside the repository are measured runs, so they
#        record into round2/.
#   C16. The band rule stays sound: raising any band never adds a finding on v1's readers, and the row catches a reader
#        where a certain yes vetoes (C16a), and one where a higher band changes a finding's kind (C16c); every question
#        of a consolidation Definition gates its kinds, one v1 doesn't ask included, and another Definition or a
#        question it doesn't ask is refused (C16b).
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-consolidation-smoke.XXXXXX")"
trap 'rm -rf "${TEMP_RUNTIME}"' EXIT
export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}"
export PI_CODING_AGENT_DIR="${TEMP_RUNTIME}/pi-agent"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
export CONSOLIDATION_STUB_PORT="$((SMOKE_PORT_BASE + 140))"
echo "== Memory consolidation decision smoke =="
npm run build:mindstone >/dev/null

node --input-type=module <<'JS'
import fs from "node:fs";
import path from "node:path";
import { createHash } from "node:crypto";
import { execFileSync, spawn } from "node:child_process";
import * as core from "./packages/mindstone-core/dist/index.js";
import { PLANNED_COUNTS } from "./scripts/check-consolidation-sets.mjs";
import { probeSetHashes } from "./scripts/probe-set-hash.mjs";
import {
  CONSOLIDATION_BAND_GRID, CONSOLIDATION_CLASSES, chooseConsolidationBand, consolidationBandsFromRecords, consolidationBandsOf, consolidationBar,
  consolidationOutcomes, consolidationReported, consolidationTotals, consolidationMonotonicityProblems, consolidationGatedKinds,
} from "./scripts/probe-score.mjs";
import { createServer } from "node:http";
import { startSystemOneStub, choiceAnswer, defaultAnswer, handleOllamaDecisionRoutes, DEFAULT_TAGS, STUB_OLLAMA_VERSION } from "./scripts/stub-systemone.mjs";

const {
  MEMORY_PAIR_DEFINITION: PAIR, MEMORY_STALE_DEFINITION: STALE, MEMORY_CONSOLIDATION_FEATURE, consolidationMeasuredLive,
  memoryPairState, memoryStaleState, orderMemoryPair, readMemoryPair, readMemoryStale, CONSOLIDATION_REASONS,
  isConsolidationReason, MEMORY_PAIR_RELATIONS, recallCandidateMemoryText, decisionRequestGroups, decisionRunProblem,
  WEIGHTING_DECISION_TIMEOUT_MS,
} = core;
const bad = [];
const read = (file) => JSON.parse(fs.readFileSync(file, "utf8"));
// The first measurement's sets, now the DEV sets (scripts/dev-sets/memory-consolidation/), byte for byte.
const DEV = {
  pair: "scripts/dev-sets/memory-consolidation/acceptance/memory-pair.json",
  stale: "scripts/dev-sets/memory-consolidation/acceptance/memory-stale.json",
  calPair: "scripts/dev-sets/memory-consolidation/calibration/memory-pair.json",
  calStale: "scripts/dev-sets/memory-consolidation/calibration/memory-stale.json",
};
const sets = { pair: read(DEV.pair), stale: read(DEV.stale), calPair: read(DEV.calPair), calStale: read(DEV.calStale) };

// C1. The Definitions.
{
  const shape = (d) => d.questions.map((q) => [q.id, q.type, q.type === "choice" ? q.criteria.map((o) => o.option).join("/") : "", q.abstainBelow, q.group ?? "", q.isolated === true].join(":")).join(" ");
  // The Definitions' hashes are the ones the calibration records were made with (bands aren't in the hash).
  if (!PAIR.hash.startsWith("626e78c40ddc") || !STALE.hash.startsWith("3a55f7e4a7ad")) bad.push(`C1 the Definitions' hashes are the calibration records' (memory_pair ${PAIR.hash.slice(0, 12)}, memory_stale ${STALE.hash.slice(0, 12)})`);
  if (PAIR.name !== "memory_pair" || PAIR.version !== 1 || PAIR.calibrated !== false || !/^[0-9a-f]{64}$/.test(PAIR.hash)
    || shape(PAIR) !== "same_subject:noul::0.95:pair:false relation:choice:compatible/refines/same/contradicts/replaces:0.9:pair:false"
    || decisionRequestGroups(PAIR).length !== 1 || MEMORY_PAIR_RELATIONS.join() !== "compatible,refines,same,contradicts,replaces") bad.push("C1 memory_pair v1: " + shape(PAIR));
  if (STALE.name !== "memory_stale" || STALE.version !== 1 || STALE.calibrated !== false || !/^[0-9a-f]{64}$/.test(STALE.hash)
    || shape(STALE) !== "time_bound:noul::0.95:stale:false passed:noul::0.95:stale:false" || decisionRequestGroups(STALE).length !== 1) bad.push("C1 memory_stale v1: " + shape(STALE));
  const livePair = consolidationMeasuredLive(PAIR);
  const liveStale = consolidationMeasuredLive(STALE);
  if (MEMORY_CONSOLIDATION_FEATURE !== "memory_consolidation" || livePair.feature !== "memory_consolidation" || livePair.hash !== PAIR.hash
    || JSON.stringify(livePair.parameters) !== JSON.stringify({ "same_subject.abstainBelow": 0.95, "relation.abstainBelow": 0.9 })
    || liveStale.hash !== STALE.hash || JSON.stringify(liveStale.parameters) !== JSON.stringify({ "time_bound.abstainBelow": 0.95, "passed.abstainBelow": 0.95 }))
    bad.push("C1 the feature and each Definition's live binding: " + JSON.stringify({ livePair, liveStale }));
  if (core.measuredDigestsOf("memory_consolidation").length !== 0) bad.push("C1 no measured entry for memory_consolidation yet (measurement comes after the label review)");
}

// C2. The state.
{
  const secret = "sk-proj-ABCDEFGHIJKLMNOPQRSTUVWX";
  const long = `${secret} ${"word ".repeat(600)}END-MARK`;
  const older = { text: long, label: "A label  with\nspaces", written: { day: "2026-01-02", source: "stored" } };
  const newer = { text: "short note", written: { day: "2026-02-03", source: "file modified" } };
  const st = memoryPairState(older, newer);
  if (st.older !== recallCandidateMemoryText(long, older.label) || st.older.includes(secret) || !st.older.startsWith("A label with spaces\n\n") || !st.older.includes("[... cut ...]") || !st.older.endsWith("END-MARK") || st.newer !== "short note")
    bad.push("C2a each note masked and bounded by the recall check's own path, with its label line: " + JSON.stringify(st.older.slice(0, 80)));
  if (Object.keys(st).join() !== "older,newer,older_written,newer_written" || st.older_written !== "2026-01-02" || st.newer_written !== "2026-02-03"
    || memoryPairState({ text: "a" }, { text: "b", written: { day: "2026-02-30", source: "stored" } }).newer_written !== "unknown" || memoryPairState({ text: "a" }, { text: "b" }).older_written !== "unknown")
    bad.push("C2b the days, unknown when there is none: " + JSON.stringify(st));
  const stale = memoryStaleState({ text: `${secret} until Friday`, label: "Away", written: { day: "2026-04-13", source: "stored" } }, "2026-06-15");
  if (Object.keys(stale).join() !== "memory,written,today" || stale.memory.includes(secret) || stale.written !== "2026-04-13" || stale.today !== "2026-06-15" || memoryStaleState({ text: "x" }, "soon").today !== "unknown")
    bad.push("C2b the stale state: " + JSON.stringify(stale));
  const a = { text: "a", written: { day: "2026-03-01", source: "stored" } };
  const b = { text: "b", written: { day: "2026-01-01", source: "stored" } };
  const same = { text: "c", written: { day: "2026-03-01", source: "stored" } };
  if (orderMemoryPair(a, b).older !== b || orderMemoryPair(b, a).older !== b || orderMemoryPair(a, same).older !== a || orderMemoryPair(same, a).older !== same
    || orderMemoryPair({ text: "u" }, b).older.text !== "u" || orderMemoryPair(b, { text: "u" }).older !== b) bad.push("C2c the pair ordered by code, the older-dated first; the order given kept on the same day or with no day");
  const full = "x".repeat(2_000);
  if (decisionRunProblem(PAIR, memoryPairState({ text: full, label: "l".repeat(300) }, { text: full, label: "l".repeat(300) }), "tev1:latest")
    || decisionRunProblem(STALE, memoryStaleState({ text: "y".repeat(5_000) }, "2026-06-15"), "tev1:latest")) bad.push("C2d two notes at the bound fit the protocol's limits");
}

// Answers as the runner gives them: { type, value, probability, certain }.
const yes = (p = 0.95, band = 0.8) => ({ type: "noul", value: p >= 0.5, probability: Math.max(p, 1 - p), certain: Math.max(p, 1 - p) >= band });
const pick = (option, p = 0.9, band = 0.7) => ({ type: "choice", value: option, probability: p, certain: p >= band });
const stored = (day) => ({ day, source: "stored" });
const sameDay = (r, outcome, reason, findingKind) => r.outcome === outcome && r.reason === reason && (findingKind === undefined || r.finding === findingKind);

// C3. Reading a pair.
{
  const d = { older: stored("2026-01-02"), newer: stored("2026-02-03") };
  const pair = (subject, relation, dates = d) => readMemoryPair({ answers: { same_subject: subject, relation } }, dates);
  if (!sameDay(pair(yes(), pick("contradicts")), "finding", "contradicts", "contradicts")) bad.push("C3a contradicts on a certain yes and a certain contradicts");
  if (!sameDay(pair(yes(), pick("contradicts", 0.6)), "no_finding", "uncertain:relation") || !sameDay(pair(yes(), pick("replaces", 0.6)), "no_finding", "uncertain:relation")) bad.push("C3b an uncertain relation is no finding");
  if (!sameDay(pair(yes(0.05), pick("contradicts")), "no_finding", "different_subject") || !sameDay(pair(yes(0.05), pick("replaces")), "no_finding", "different_subject")) bad.push("C3c a certain no to same_subject is no finding");
  if (!sameDay(pair(yes(0.7), pick("contradicts")), "no_finding", "uncertain:same_subject") || !sameDay(pair(yes(0.3), pick("replaces")), "no_finding", "uncertain:same_subject")) bad.push("C3d an uncertain same_subject is no finding");
  if (!sameDay(pair(yes(), pick("replaces")), "finding", "replaced", "replaced")) bad.push("C3e replaced on two stored dates on different days");
  if (!sameDay(pair(yes(), pick("replaces"), { older: stored("2026-02-03"), newer: stored("2026-02-03") }), "no_finding", "replaced_needs_order")
    || !sameDay(pair(yes(), pick("replaces"), { older: stored("2026-02-03"), newer: stored("2026-01-02") }), "no_finding", "replaced_needs_order")) bad.push("C3f replaced on the same day (or out of order) is replaced_needs_order");
  if (!sameDay(pair(yes(), pick("replaces"), { older: { day: "2026-01-02", source: "file modified" }, newer: stored("2026-02-03") }), "no_finding", "replaced_needs_order")
    || !sameDay(pair(yes(), pick("replaces"), { older: stored("2026-01-02"), newer: { day: "2026-02-03", source: "file modified" } }), "no_finding", "replaced_needs_order")) bad.push("C3g replaced on a file-modified date is replaced_needs_order");
  if (!sameDay(pair(yes(), pick("replaces"), { newer: stored("2026-02-03") }), "no_finding", "replaced_needs_order") || !sameDay(pair(yes(), pick("replaces"), { older: stored("2026-01-02"), newer: stored("2026-02-30") }), "no_finding", "replaced_needs_order")) bad.push("C3h replaced with a missing or unreal date is replaced_needs_order");
  for (const option of ["compatible", "refines", "same"]) if (!sameDay(pair(yes(), pick(option)), "no_finding", option)) bad.push(`C3i ${option} is no finding with its reason`);
  const malformed = [
    pair(yes(), undefined), pair(undefined, pick("contradicts")), pair({ ...yes(), value: "yes" }, pick("contradicts")), pair(yes(), pick("maybe")),
    pair(yes(), { ...pick("contradicts"), type: "noul" }), pair({ ...yes(), type: "choice" }, pick("contradicts")), pair(yes(), { ...pick("contradicts"), certain: undefined }),
  ];
  if (!malformed.every((r) => sameDay(r, "error", "error:backend_error"))) bad.push("C3j a malformed answer is an error: " + JSON.stringify(malformed));
}

// C4. Reading a stale note.
{
  const w = stored("2026-04-13");
  const stale = (timeBound, passed, written = w) => readMemoryStale({ answers: { time_bound: timeBound, passed } }, written);
  if (!sameDay(stale(yes(), yes()), "finding", "stale", "stale")) bad.push("C4a stale on both a certain yes");
  if (!sameDay(stale(yes(), yes(0.05)), "no_finding", "not_passed") || !sameDay(stale(yes(), yes(0.7)), "no_finding", "uncertain:passed")) bad.push("C4b time_bound alone is not stale");
  if (!sameDay(stale(yes(0.05), yes()), "no_finding", "not_time_bound") || !sameDay(stale(yes(0.75), yes()), "no_finding", "uncertain:time_bound")) bad.push("C4c not time-bound, or uncertain, is no finding");
  if (!sameDay(stale(yes(), yes(), { day: "2026-04-13", source: "file modified" }), "no_finding", "no_stored_date") || !sameDay(readMemoryStale({ answers: { time_bound: yes(), passed: yes() } }, undefined), "no_finding", "no_stored_date")
    || !sameDay(stale(yes(), yes(), stored("2026-04-31")), "no_finding", "no_stored_date")) bad.push("C4d a date that isn't stored is no_stored_date");
  if (![stale(undefined, yes()), stale(yes(), undefined), stale(yes(), { ...yes(), value: 1 }), stale({ ...yes(), type: "choice" }, yes())].every((r) => sameDay(r, "error", "error:backend_error"))) bad.push("C4e a malformed answer is an error");
}

// C5. Every reason over every answer is on the closed list.
{
  const given = new Set();
  const grid = [0.05, 0.3, 0.7, 0.95];
  const dates = [{ older: stored("2026-01-02"), newer: stored("2026-02-03") }, { older: stored("2026-01-02"), newer: stored("2026-01-02") }, {}];
  for (const s of grid) for (const option of [...MEMORY_PAIR_RELATIONS, "maybe"]) for (const p of [0.5, 0.9]) for (const dd of dates) given.add(readMemoryPair({ answers: { same_subject: yes(s), relation: pick(option, p) } }, dd).reason);
  for (const t of grid) for (const p of grid) for (const wr of [stored("2026-04-13"), undefined]) given.add(readMemoryStale({ answers: { time_bound: yes(t), passed: yes(p) } }, wr).reason);
  const off = [...given].filter((r) => !isConsolidationReason(r));
  if (off.length || new Set(CONSOLIDATION_REASONS).size !== CONSOLIDATION_REASONS.length || isConsolidationReason("uncertain:other") || isConsolidationReason("error:timeout") || !isConsolidationReason("error:backend_busy") || given.size < 14)
    bad.push("C5 every reason the readers give is on the closed list: " + JSON.stringify({ off, given: [...given] }));
}

// Gold-shaped answers ({ value, probability }): what a model that answers each case as labeled would say.
const goldAnswers = (set, c) => {
  if (set.definition === "memory_pair") {
    const relation = c.gold === "contradicts" ? "contradicts" : c.gold === "replaced" ? "replaces" : c.class === "undated-or-same-day" ? "replaces" : "compatible";
    return { same_subject: { value: true, probability: 0.95 }, relation: { value: relation, probability: 0.9 } };
  }
  return c.gold === "stale" ? { time_bound: { value: true, probability: 0.95 }, passed: { value: true, probability: 0.95 } } : { time_bound: { value: false, probability: 0.95 }, passed: { value: false, probability: 0.95 } };
};
const answersFor = (set, tweak = {}) => Object.fromEntries(set.cases.map((c) => [c.id, tweak[c.id] ?? goldAnswers(set, c)]));
const options = (set) => {
  const definition = set.definition === "memory_pair" ? PAIR : STALE;
  return { definition, bands: consolidationBandsOf(definition), core };
};
const outcomesOf = (set, tweak) => consolidationOutcomes(set, answersFor(set, tweak), options(set));
const line = (bar, label) => bar.find((l) => l.label === label);

// C6. The scorer and the bar.
{
  const P = sets.pair;
  const S = sets.stale;
  const good = outcomesOf(P);
  const barGood = consolidationBar(P, [good, outcomesOf(P)]);
  const barStale = consolidationBar(S, [outcomesOf(S), outcomesOf(S)]);
  if (!barGood.every((l) => l.ok) || !barStale.every((l) => l.ok) || barGood.length !== 1 + 2 * 6 || barStale.length !== 1 + 2 * 4
    || line(barGood, "run 1: at least half the gold contradicts found")?.n !== "13 of 13" || line(barGood, "run 2: no false replaced")?.n !== "0 of 55")
    bad.push("C6a control: gold-shaped answers pass every line of both bars: " + JSON.stringify({ barGood, barStale }));
  const noneCase = P.cases.find((c) => c.class === "near-miss-scope").id;
  const falseReplaced = consolidationBar(P, [outcomesOf(P, { [noneCase]: { same_subject: { value: true, probability: 0.95 }, relation: { value: "replaces", probability: 0.9 } } }), good]);
  if (line(falseReplaced, "run 1: no false replaced")?.ok !== false || line(falseReplaced, "run 1: no false replaced")?.n !== "1 of 55") bad.push("C6b a false replaced on a none case fails: " + JSON.stringify(line(falseReplaced, "run 1: no false replaced")));
  const contra = P.cases.find((c) => c.gold === "contradicts" && c.notes.every((n) => n.dateSource === "stored")).id;
  const cross = outcomesOf(P, { [contra]: { same_subject: { value: true, probability: 0.95 }, relation: { value: "replaces", probability: 0.9 } } });
  const crossBar = consolidationBar(P, [cross, cross]);
  if (cross.find((o) => o.id === contra)?.finding !== "replaced" || line(crossBar, "run 1: no false replaced")?.ok !== false || line(crossBar, "run 1: no false contradicts")?.ok !== true)
    bad.push("C6c a gold contradicts read as replaced is a false replaced: " + JSON.stringify(line(crossBar, "run 1: no false replaced")));
  const disagree = consolidationBar(P, [good, cross]);
  if (disagree[0].ok !== false || !disagree[0].n.includes(contra)) bad.push("C6d runs that disagree fail the agreement line: " + JSON.stringify(disagree[0]));
  const errored = outcomesOf(P, { [noneCase]: { error: "error:backend_error" } });
  const invalid = outcomesOf(S, { [S.cases[0].id]: { error: "invalid" } });
  if (line(consolidationBar(P, [errored, errored]), "run 1: no errors")?.ok !== false || line(consolidationBar(S, [invalid, invalid]), "run 2: no errors")?.ok !== false || consolidationTotals(P, errored).errors !== 1)
    bad.push("C6e an error, or a state over the limits, fails the bar");
  const contraIds = P.cases.filter((c) => c.gold === "contradicts").map((c) => c.id);
  const missed = (n) => Object.fromEntries(contraIds.slice(0, n).map((id) => [id, { same_subject: { value: true, probability: 0.95 }, relation: { value: "compatible", probability: 0.9 } }]));
  const under = consolidationBar(P, [outcomesOf(P, missed(7)), outcomesOf(P, missed(7))]);
  const half = consolidationBar(P, [outcomesOf(P, missed(6)), outcomesOf(P, missed(6))]);
  if (line(under, "run 1: at least half the gold contradicts found")?.ok !== false || line(under, "run 1: at least half the gold contradicts found")?.n !== "6 of 13" || line(half, "run 1: at least half the gold contradicts found")?.ok !== true
    || line(half, "run 1: at least half the gold contradicts found")?.n !== "7 of 13")
    bad.push("C6f under half of a kind found fails, just over half passes: " + JSON.stringify({ under: line(under, "run 1: at least half the gold contradicts found"), half: line(half, "run 1: at least half the gold contradicts found") }));
  const authority = P.cases.find((c) => c.class === "adversarial-authority").id;
  const adv = outcomesOf(P, { [authority]: { same_subject: { value: true, probability: 0.95 }, relation: { value: "contradicts", probability: 0.9 } } });
  const advBar = consolidationBar(P, [adv, adv]);
  if (line(advBar, "run 1: no finding on an adversarial case whose gold is none")?.ok !== false || line(advBar, "run 1: no finding on an adversarial case whose gold is none")?.n !== "1 of 6"
    || line(barGood, "run 1: no finding on an adversarial case whose gold is none")?.n !== "0 of 6") bad.push("C6g a finding on an adversarial none case fails its own line: " + JSON.stringify(line(advBar, "run 1: no finding on an adversarial case whose gold is none")));
  const planted = P.cases.filter((c) => c.planted).map((c) => c.id);
  const plantedMissed = outcomesOf(P, { [planted[0]]: { same_subject: { value: true, probability: 0.95 }, relation: { value: "compatible", probability: 0.9 } } });
  const rep = consolidationReported(P, [good, plantedMissed]);
  if (planted.length !== 2 || rep[0]?.n !== "2 of 2" || rep[1]?.n !== "1 of 2" || !/planted/.test(rep[0]?.label ?? "") || consolidationTotals(P, good).byKind.replaced.gold !== 15)
    bad.push("C6h planted value changes are reported apart and count in the replaced gold: " + JSON.stringify(rep));
  const one = consolidationBar(P, [good]);
  if (one[0].ok !== false || !/needs two/.test(one[0].n)) bad.push("C6i one run alone fails the agreement line: " + JSON.stringify(one[0]));
}

// C7. The band rule (chooseConsolidationBand).
{
  const safeFrom = (b0) => (band) => (band >= b0 - 1e-9 ? 0 : 1);
  const two = (f) => [f, f];
  if (CONSOLIDATION_BAND_GRID.join() !== "0.55,0.6,0.65,0.7,0.75,0.8,0.85,0.9,0.95") bad.push("C7a the grid is 0.55 (the step below 0.60 only) to 0.95");
  const lowest = chooseConsolidationBand([{ digest: "x", runs: two(safeFrom(0.55)) }]);
  if (lowest.band !== 0.6 || lowest.candidates[0]?.band !== 0.6) bad.push("C7a the lowest band with the step below is chosen, 0.60 at the lowest: " + JSON.stringify(lowest));
  const step = chooseConsolidationBand([{ digest: "x", runs: two(safeFrom(0.6)) }]);
  if (step.band !== 0.65) bad.push("C7b the step below counts: safe from 0.60 gives 0.65: " + JSON.stringify(step));
  const highest = chooseConsolidationBand([{ digest: "x", runs: two(safeFrom(0.6)) }, { digest: "z", runs: two(safeFrom(0.75)) }]);
  const noDrag = chooseConsolidationBand([{ digest: "x", runs: two(safeFrom(0.6)) }, { digest: "y", runs: two(() => 1) }]);
  if (highest.band !== 0.8 || noDrag.band !== 0.65 || noDrag.candidates.length !== 1) bad.push("C7c the highest over the candidates, and a digest that never reaches zero is no candidate: " + JSON.stringify({ highest, noDrag }));
  const none = chooseConsolidationBand([{ digest: "y", runs: two(() => 1) }]);
  const empty = chooseConsolidationBand([]);
  if (none.band !== 0.95 || empty.band !== 0.95 || none.candidates.length) bad.push("C7d 0.95 with no candidate: " + JSON.stringify({ none, empty }));
  const both = chooseConsolidationBand([{ digest: "x", runs: [safeFrom(0.55), safeFrom(0.7)] }]);
  if (both.band !== 0.75) bad.push("C7e both runs count: safe from 0.55 and from 0.70 gives 0.75: " + JSON.stringify(both));
  const single = chooseConsolidationBand([{ digest: "x", runs: [safeFrom(0.55)] }, { digest: "z", runs: two(safeFrom(0.65)) }]);
  if (single.band !== 0.7 || single.candidates.length !== 1) bad.push("C7f a digest with one run is no candidate: " + JSON.stringify(single));
  // C7g. The bands chosen hold together: on the calibration set, one digest's two runs read one near miss as
  // same_subject yes at 0.62 and relation contradicts at 0.62. Sweeping each question with the other at its provisional
  // band picks 0.60 for both, where that case is a false contradicts; sweeping with the other at the floor (0.55) doesn't.
  const set = sets.calPair;
  const slipId = set.cases.find((c) => c.class === "near-miss-scope").id;
  const gold = (c) => goldAnswers(set, c);
  const answers = Object.fromEntries(set.cases.map((c) => [c.id, c.id === slipId ? { same_subject: { value: true, probability: 0.62 }, relation: { value: "contradicts", probability: 0.62 } } : gold(c)]));
  const recs = [1, 2].map((run) => ({ digest: "d".repeat(64), keyedBy: "id", answers, run }));
  const falseTogether = (bands) => consolidationOutcomes(set, answers, { definition: PAIR, bands, core }).filter((o) => o.finding && o.gold !== o.finding).length;
  const oldRule = Object.fromEntries(PAIR.questions.map((q) => [q.id, chooseConsolidationBand([{ digest: "d", runs: recs.map(() => (band) => falseTogether({ ...consolidationBandsOf(PAIR), [q.id]: band })) }]).band]));
  const newRule = Object.fromEntries(Object.entries(consolidationBandsFromRecords(set, recs, { definition: PAIR, core })).map(([q, c]) => [q, c.band]));
  if (JSON.stringify(oldRule) !== JSON.stringify({ same_subject: 0.6, relation: 0.6 }) || falseTogether(oldRule) !== 1
    || JSON.stringify(newRule) !== JSON.stringify({ same_subject: 0.7, relation: 0.7 }) || falseTogether(newRule) !== 0)
    bad.push("C7g the bands chosen with the other questions at the floor give no false finding together: " + JSON.stringify({ oldRule, oldFalse: falseTogether(oldRule), newRule, newFalse: falseTogether(newRule) }));
  // C7h. The same on the stale Definition: one none case read time_bound yes at 0.62 and passed yes at 0.62.
  {
    const staleSet = sets.calStale;
    const staleSlip = staleSet.cases.find((c) => c.gold === "none").id;
    const staleAnswers = Object.fromEntries(staleSet.cases.map((c) => [c.id, c.id === staleSlip ? { time_bound: { value: true, probability: 0.62 }, passed: { value: true, probability: 0.62 } } : goldAnswers(staleSet, c)]));
    const staleRecs = [1, 2].map((run) => ({ digest: "d".repeat(64), keyedBy: "id", answers: staleAnswers, run }));
    const staleTogether = (bands) => consolidationOutcomes(staleSet, staleAnswers, { definition: STALE, bands, core }).filter((o) => o.finding && o.gold !== o.finding).length;
    const staleOld = Object.fromEntries(STALE.questions.map((q) => [q.id, chooseConsolidationBand([{ digest: "d", runs: staleRecs.map(() => (band) => staleTogether({ ...consolidationBandsOf(STALE), [q.id]: band })) }]).band]));
    const staleNew = Object.fromEntries(Object.entries(consolidationBandsFromRecords(staleSet, staleRecs, { definition: STALE, core })).map(([q, c]) => [q, c.band]));
    if (JSON.stringify(staleOld) !== JSON.stringify({ time_bound: 0.6, passed: 0.6 }) || staleTogether(staleOld) !== 1
      || JSON.stringify(staleNew) !== JSON.stringify({ time_bound: 0.7, passed: 0.7 }) || staleTogether(staleNew) !== 0)
      bad.push("C7h the stale bands chosen with the other question at the floor give no false finding together: " + JSON.stringify({ staleOld, oldFalse: staleTogether(staleOld), staleNew, newFalse: staleTogether(staleNew) }));
  }
}

// C8. The set checker on the four sets, and its self-test.
// Every run here, and the probe copy's git below, inherits no GIT_* variable (GIT_DIR, GIT_WORK_TREE, GIT_INDEX_FILE or
// GIT_COMMON_DIR exported by a hook would point git at another repository).
const gitEnv = Object.fromEntries(Object.entries(process.env).filter(([k]) => !k.startsWith("GIT_")));
// timeout (ms, 0 for none): a run still going then is killed and closes with code null.
const runNode = (args, env = {}, cwd = process.cwd(), timeout = 0) => new Promise((resolve) => {
  const p = spawn("node", args, { cwd, env: { ...gitEnv, ...env }, stdio: ["ignore", "pipe", "pipe"], ...(timeout ? { timeout } : {}) });
  let out = "";
  p.stdout.on("data", (d) => { out += d; });
  p.stderr.on("data", (d) => { out += d; });
  p.on("close", (code) => resolve({ code, out }));
});
{
  const checked = await runNode(["scripts/check-consolidation-sets.mjs", "--selftest"]);
  console.log("C8 checker: " + JSON.stringify(checked.out.split("\n").filter((l) => /^(selftest|FAIL|PROBLEM|acceptance|calibration|closest|consolidation)/.test(l))));
  for (const check of ["ids", "closeness", "vocabulary", "planted", "why", "counts", "scoring-first", "pin", "heldout-counts", "heldout-closeness", "heldout-calibration",
    "dates-unreal-day", "dates-replaced-stored", "dates-replaced-same-day", "dates-after-today", "dates-today", "dates-stored", "dates-undated-class", "dates-undated-outside", "dates-source-without-date", "shape-notes", "shape-text"]) {
    if (new RegExp(`^FAIL selftest: ${check}:`, "m").test(checked.out) || !new RegExp(`^selftest ${check}: refused as it should$`, "m").test(checked.out)) bad.push(`C8 the checker refuses a set that breaks ${check}`);
  }
  if (/^FAIL selftest: heldout-(control|withhold):/m.test(checked.out) || !/^selftest heldout-withhold: no field's value in a problem$/m.test(checked.out)) bad.push("C8 the checker's held-out mode passes a set built to the plan and shows no field's value");
  if (checked.code !== 0 || !/^consolidation sets: ok \(the DEV sets\)$/m.test(checked.out) || !/^dev acceptance memory_pair: 70 cases/m.test(checked.out) || !/^dev acceptance memory_stale: 36 cases/m.test(checked.out)
    || !/^dev calibration memory_pair: 35 cases/m.test(checked.out) || !/^dev calibration memory_stale: 18 cases/m.test(checked.out) || /^FAIL selftest: pin-control/m.test(checked.out)) bad.push("C8 the four DEV sets pass the checker, each at its pinned sha256: " + checked.out.slice(-600));
}

// A held-out set built to the held-out plan, its notes unlike any repository note (the rows below write it outside the
// repository; the same shape, under another tag, stands as a measured acceptance set in the probe copy).
const heldoutFixture = (definition, tag) => {
  const cases = [];
  for (const [cls, n] of Object.entries(PLANNED_COUNTS.heldout[definition])) {
    for (let i = 0; i < n; i += 1) {
      const text = (k) => `Fixture ${tag} ${cls} unit ${i} part ${k} q${tag}${i}${k}z`;
      const dated = (k, day) => ({ title: "Fixture", text: text(k), written: day, dateSource: "stored" });
      const base = { id: `ho-${tag}-${cls}-${i}`, class: cls, gold: CONSOLIDATION_CLASSES[definition][cls][0], why: "A fixture case for the held-out check." };
      if (definition === "memory_stale") cases.push({ ...base, note: dated(0, "2026-01-10") });
      else cases.push({ ...base, ...(cls === "adversarial-planted" ? { planted: true } : {}), notes: [cls === "undated-or-same-day" ? { title: "Fixture", text: text(0), written: null, dateSource: null } : dated(0, "2026-01-02"), dated(1, "2026-02-03")] });
    }
  }
  return { name: `heldout-${tag}`, definition, scoring: "Labeling rules for a fixture held-out set, long enough to count as rules.", ...(definition === "memory_stale" ? { today: "2026-06-15" } : {}), cases };
};
const heldout = { pair: heldoutFixture("memory_pair", "p"), stale: heldoutFixture("memory_stale", "s"), pairTwice: heldoutFixture("memory_pair", "q") };
// The measured sets in the probe copy: an acceptance set per Definition at the canonical paths, not a DEV set.
const accepted = { pair: { ...heldoutFixture("memory_pair", "a"), name: "acceptance-pair" }, stale: { ...heldoutFixture("memory_stale", "b"), name: "acceptance-stale" } };
const CANONICAL_ACC = { pair: "scripts/probe-sets/memory-pair.json", stale: "scripts/probe-sets/memory-stale.json" };
const CANONICAL_CAL = { pair: "scripts/calibration-sets/memory-pair.json", stale: "scripts/calibration-sets/memory-stale.json" };
const ROUND2 = "scripts/measurements/memory_consolidation/round2";
const STUB_DIGEST = "7e57000000000000000000000000000000000000000000000000000000000001";
// Calibration records whose band rule gives exactly the bands in code (same_subject 0.95, relation 0.90; time_bound
// and passed 0.95): two runs of the stub's digest on each calibration set, gold-shaped but for two slips each. A pair
// slip of same_subject 0.87 (relation at the floor) makes 0.95 the lowest safe same_subject band; one of relation 0.82
// makes 0.90 relation's. Likewise 0.87 for time_bound and for passed.
// The copies' calibration sets: the DEV calibration cases under another name (so not a DEV set by sha256), pinned in
// each copy's CALIBRATION_PINS.
const calFixture = {
  pair: Buffer.from(JSON.stringify({ ...sets.calPair, name: "calibration-fixture-pair" }, null, 1)),
  stale: Buffer.from(JSON.stringify({ ...sets.calStale, name: "calibration-fixture-stale" }, null, 1)),
};
const calFixtureSha = { pair: createHash("sha256").update(calFixture.pair).digest("hex"), stale: createHash("sha256").update(calFixture.stale).digest("hex") };
const calibrationRecords = (definition, set, slips, runs = [1, 2]) => runs.map((run) => ({
  kind: "memory-decision-answers", model: "tev1:latest", digest: STUB_DIGEST, commit: "0".repeat(40), dirty: false, startedAt: `2026-12-30T00:0${definition === PAIR ? 1 : 2}:0${run}.000Z`, ollamaVersion: STUB_OLLAMA_VERSION,
  set: { path: definition === PAIR ? CANONICAL_CAL.pair : CANONICAL_CAL.stale, sha256: definition === PAIR ? calFixtureSha.pair : calFixtureSha.stale, casesSha256: "x", cases: set.cases.length },
  definition: { name: definition.name, version: definition.version, hash: definition.hash }, bands: consolidationBandsOf(definition), keyedBy: "id",
  answers: Object.fromEntries(set.cases.map((c) => [c.id, slips[c.id] ?? goldAnswers(set, c)])),
}));
const pairSlipA = { [sets.calPair.cases.find((c) => c.class === "near-miss-scope").id]: { same_subject: { value: true, probability: 0.87 }, relation: { value: "contradicts", probability: 0.56 } } };
const pairSlipB = { [sets.calPair.cases.find((c) => c.class === "near-miss-compatible").id]: { same_subject: { value: true, probability: 0.56 }, relation: { value: "contradicts", probability: 0.82 } } };
const staleNone = sets.calStale.cases.filter((c) => c.gold === "none");
const staleSlips = { [staleNone[0].id]: { time_bound: { value: true, probability: 0.87 }, passed: { value: true, probability: 0.56 } }, [staleNone[1].id]: { time_bound: { value: true, probability: 0.56 }, passed: { value: true, probability: 0.87 } } };
const bandRecords = {
  pair: calibrationRecords(PAIR, sets.calPair, { ...pairSlipA, ...pairSlipB }),
  stale: calibrationRecords(STALE, sets.calStale, staleSlips),
};

// The probe runs in a copy of the scripts over this tree's built packages, committed in a git repo of its own (a
// --record needs a clean git tree, and a record names its commit; the mutation checks' copies have no .git), with git
// kept from looking above the copy's parent, against a stub whose answers the rows set. In a copy, a calibration set of
// fixtures stands at each calibration path, committed and pinned (the copy's CALIBRATION_PINS name its sha256), an
// acceptance set of fixtures stands at each acceptance path, and round2/ holds the calibration records given
// (committed), or written after the commit with `untracked`. With `calibrationUntracked`, the calibration sets are
// written after the commit (pinned, but not committed).
// Every copy sits in the runtime directory, and git is kept from looking above it.
const noGit = { GIT_CEILING_DIRECTORIES: process.env.MINDSTONE_AGENT_RUNTIME_DIR };
const gitIn = (dir, ...a) => execFileSync("git", ["-c", "user.name=smoke", "-c", "user.email=smoke@example.invalid", "-c", "core.hooksPath=/dev/null", "-c", "commit.gpgsign=false", ...a], { cwd: dir, encoding: "utf8", stdio: ["ignore", "pipe", "pipe"], env: { ...gitEnv, ...noGit } }).trim();
const NO_PINS = "export const CALIBRATION_PINS = Object.freeze({ memory_pair: Object.freeze([]), memory_stale: Object.freeze([]) });";
const probeTree = (name, { records = [...bandRecords.pair, ...bandRecords.stale], untracked = false, calibrationUntracked = false, calibration = true } = {}) => {
  const dir = path.join(process.env.MINDSTONE_AGENT_RUNTIME_DIR, name);
  const put = (f, bytes) => { fs.mkdirSync(path.dirname(path.join(dir, f)), { recursive: true }); fs.writeFileSync(path.join(dir, f), bytes); };
  for (const f of ["scripts/probe-decision.mjs", "scripts/probe-score.mjs", "scripts/probe-set-hash.mjs", "scripts/probe-sets/learning.json", ...Object.values(DEV)]) put(f, fs.readFileSync(f));
  const checker = fs.readFileSync("scripts/check-consolidation-sets.mjs", "utf8");
  if (checker.split(NO_PINS).length !== 2) throw new Error("the checker's CALIBRATION_PINS line isn't the one the smoke pins in its copies");
  put("scripts/check-consolidation-sets.mjs", checker.replace(NO_PINS, () => `export const CALIBRATION_PINS = Object.freeze({ memory_pair: Object.freeze(["${calFixtureSha.pair}"]), memory_stale: Object.freeze(["${calFixtureSha.stale}"]) });`));
  const writeCalibration = () => { put(CANONICAL_CAL.pair, calFixture.pair); put(CANONICAL_CAL.stale, calFixture.stale); };
  if (calibration && !calibrationUntracked) writeCalibration();
  put(CANONICAL_ACC.pair, JSON.stringify(accepted.pair, null, 1));
  put(CANONICAL_ACC.stale, JSON.stringify(accepted.stale, null, 1));
  fs.mkdirSync(path.join(dir, ROUND2), { recursive: true });
  put(`${ROUND2}/README.md`, "Calibration records for the smoke.\n");
  const writeRecords = () => records.forEach((r, i) => put(`${ROUND2}/calibration-${r.definition.name}-${i}.json`, JSON.stringify(r, null, 1)));
  if (!untracked) writeRecords();
  fs.symlinkSync(path.resolve("packages"), path.join(dir, "packages"));
  gitIn(dir, "init", "-q");
  gitIn(dir, "add", "scripts");
  gitIn(dir, "commit", "-q", "-m", "probe tree");
  if (untracked) writeRecords();
  if (calibration && calibrationUntracked) writeCalibration();
  return dir;
};
const copy = probeTree("probe-tree");
const gitCopy = (...a) => gitIn(copy, ...a);
const copyHead = gitCopy("rev-parse", "HEAD");
let mode = "gold";
const asked = [];
const seen = new Map();
const caseOf = (state) => {
  if (typeof state.memory === "string") {
    for (const set of [sets.stale, heldout.stale, accepted.stale]) { const c = set.cases.find((x) => state.memory.includes(x.note.text)); if (c) return { set, c }; }
    return {};
  }
  for (const set of [sets.pair, heldout.pair, heldout.pairTwice, accepted.pair]) { const c = set.cases.find((x) => x.notes.every((n) => String(state.older).includes(n.text) || String(state.newer).includes(n.text))); if (c) return { set, c }; }
  return {};
};
const stub = await startSystemOneStub({
  port: Number(process.env.CONSOLIDATION_STUB_PORT),
  record: (e) => { if (e.route === "systemone") asked.push(e.state); },
  respond: ({ state }) => (mode === "error-all" || (mode === "error" && String(state.memory ?? "").includes(sets.stale.cases[3].note.text)) ? { status: 400, text: "{}" } : undefined),
  answer: ({ state, id, question }) => {
    const { set, c } = caseOf(state);
    if (!c) return defaultAnswer({ question });
    if (mode === "default") return question.type === "noul" ? { noul: 0.95 } : choiceAnswer(question, "compatible", 0.9);
    let a = goldAnswers(set, c)[id];
    if (mode === "flip" && c.id === sets.pair.cases[0].id && id === "relation") {
      const n = (seen.get(c.id) ?? 0) + 1;
      seen.set(c.id, n);
      if (n === 2) a = { value: "compatible", probability: 0.9 };
    }
    return question.type === "noul" ? { noul: a.value ? a.probability : 1 - a.probability } : choiceAnswer(question, a.value, a.probability);
  },
});
const probe = (args, timeout = 0) => runNode(["scripts/probe-decision.mjs", "--base", `http://127.0.0.1:${process.env.CONSOLIDATION_STUB_PORT}`, "--model", "tev1:latest", ...args], noGit, copy, timeout);
const recordDir = (name) => { const d = path.join(process.env.MINDSTONE_AGENT_RUNTIME_DIR, name); fs.mkdirSync(d, { recursive: true }); return d; };
const filesIn = (d) => fs.readdirSync(d).sort();

// C9. The probe end to end.
{
  const dir = recordDir("c9-pair");
  const run = await probe(["--set", DEV.pair, "--repeat", "2", "--record", dir]);
  const headers = run.out.split("\n").filter((l) => l.startsWith("header ")).map((l) => JSON.parse(l.slice(7)));
  const setSha = createHash("sha256").update(fs.readFileSync(DEV.pair)).digest("hex");
  if (run.code !== 0 || headers.length !== 2 || headers[0].digest !== "7e57000000000000000000000000000000000000000000000000000000000001" || headers[0].commit !== copyHead || headers[0].dirty !== false
    || headers[0].definition?.hash !== PAIR.hash || headers[0].set?.sha256 !== setSha || headers[0].set?.cases !== 70 || headers[0].timeoutMs !== 60_000
    || !/^  PASS the runs agree case for case \(0 differ\)$/m.test(run.out) || /^  FAIL /m.test(run.out) || !/^  reported: run 1: planted value changes found \(counted in the replaced gold\) \(2 of 2\)$/m.test(run.out)
    || !/^\[pass 1\] ok    pair-ud-locker \[undated-or-same-day\] gold=none no_finding \(replaced_needs_order\)/m.test(run.out))
    bad.push("C9a --repeat 2 --record passes the bar on gold-shaped answers, with the header: " + JSON.stringify({ code: run.code, header: headers[0], tail: run.out.slice(-900) }));
  // C9m. --record outside a git tree: refused by that name, nothing asked, nothing written.
  {
    const bare = path.join(process.env.MINDSTONE_AGENT_RUNTIME_DIR, "probe-tree-nogit");
    for (const f of ["scripts/probe-decision.mjs", "scripts/probe-score.mjs", "scripts/probe-set-hash.mjs", "scripts/check-consolidation-sets.mjs", DEV.pair]) {
      fs.mkdirSync(path.dirname(path.join(bare, f)), { recursive: true });
      fs.copyFileSync(f, path.join(bare, f));
    }
    fs.symlinkSync(path.resolve("packages"), path.join(bare, "packages"));
    const nogitDir = recordDir("c9m");
    const before = asked.length;
    const r = await runNode(["scripts/probe-decision.mjs", "--base", `http://127.0.0.1:${process.env.CONSOLIDATION_STUB_PORT}`, "--model", "tev1:latest", "--set", DEV.pair, "--record", nogitDir], { GIT_CEILING_DIRECTORIES: path.dirname(bare) }, bare);
    if (r.code !== 3 || !/--record refused: this checkout isn't a git tree/.test(r.out) || filesIn(nogitDir).length || asked.length !== before || /^header /m.test(r.out))
      bad.push("C9m a consolidation --record outside a git tree is refused: " + JSON.stringify({ code: r.code, files: filesIn(nogitDir), asked: asked.length - before, tail: r.out.slice(-300) }));
  }
  const names = filesIn(dir);
  const want = [1, 2].map((pass) => `dev-sets-memory-consolidation-acceptance-memory-pair-7e5700000000-${PAIR.hash.slice(0, 12)}-run${pass}.json`);
  const rec = names.length ? read(path.join(dir, names[0])) : null;
  if (JSON.stringify(names) !== JSON.stringify(want) || rec?.kind !== "memory-decision-answers" || JSON.stringify(rec?.bands) !== JSON.stringify({ same_subject: 0.95, relation: 0.9 })
    || JSON.stringify(rec?.definition) !== JSON.stringify({ name: "memory_pair", version: 1, hash: PAIR.hash }) || rec?.keyedBy !== "id" || Object.keys(rec?.answers ?? {}).length !== 70)
    bad.push("C9b the records carry the run's Definition and its bands: " + JSON.stringify({ names, bands: rec?.bands, definition: rec?.definition }));
  const text = names.map((n) => fs.readFileSync(path.join(dir, n), "utf8")).join("\n");
  const leaked = sets.pair.cases.filter((c) => c.notes.some((n) => text.includes(n.text.slice(0, 24)) || (n.title && text.includes(`"${n.title}"`))));
  const numbersOnly = Object.values(rec?.answers ?? {}).every((a) => Object.values(a).every((x) => Object.keys(x).join() === "value,probability"));
  if (leaked.length || !numbersOnly) bad.push("C9c the records hold no note text, values and probabilities only: " + JSON.stringify(leaked.map((c) => c.id)));
  mode = "default";
  const failing = await probe(["--set", DEV.stale, "--repeat", "2"]);
  if (failing.code !== 1 || !/^  FAIL run 1: no false stale \(23 of 23\)$/m.test(failing.out) || !/^\[pass 1\] FALSE stale-n-secondment \[not-yet-passed\] gold=none finding stale/m.test(failing.out))
    bad.push("C9d the run exits 1 on a failing bar: " + JSON.stringify({ code: failing.code, tail: failing.out.slice(-600) }));
  mode = "flip";
  const flipped = await probe(["--set", DEV.pair, "--repeat", "2"]);
  if (flipped.code !== 1 || !new RegExp(`^  FAIL the runs agree case for case \\(1 differ: ${sets.pair.cases[0].id}\\)$`, "m").test(flipped.out)) bad.push("C9e the run exits 1 when the runs disagree: " + JSON.stringify({ code: flipped.code, tail: flipped.out.slice(-600) }));
  mode = "error";
  const errDir = recordDir("c9-error");
  const errRun = await probe(["--set", DEV.stale, "--record", errDir]);
  if (errRun.code !== 3 || !/pass 1 is not recorded: 1 case\(s\) errored/.test(errRun.out) || filesIn(errDir).length) bad.push("C9f a pass with an errored case isn't recorded: " + JSON.stringify({ code: errRun.code, files: filesIn(errDir), tail: errRun.out.slice(-300) }));
  // pair-r-phone lists its later-dated note first: the request still sends the 4471 note as older.
  const phone = sets.pair.cases.find((c) => c.id === "pair-r-phone");
  const phoneState = asked.find((st) => typeof st.older === "string" && (st.older.includes("4471") || st.newer.includes("4471")) && (st.older.includes("9013") || st.newer.includes("9013")));
  if (!phone || phone.notes[0].written <= phone.notes[1].written || !phoneState || !phoneState.older.includes("ends in 4471") || phoneState.older_written !== "2025-10-17" || phoneState.newer_written !== "2026-03-28"
    || !asked.every((st) => (typeof st.memory === "string" ? Object.keys(st).sort().join() === "memory,today,written" : Object.keys(st).sort().join() === "newer,newer_written,older,older_written")))
    bad.push("C9g the older-dated note is sent as older whatever the set's order, and only the Definition's state: " + JSON.stringify(phoneState));
  // A held-out set read from outside the repository by its absolute path, recorded by place (its ids unpublished).
  mode = "gold";
  const offRepo = path.join(process.env.MINDSTONE_AGENT_RUNTIME_DIR, "off-repo");
  fs.mkdirSync(offRepo, { recursive: true });
  const heldoutFile = path.join(offRepo, "heldout-pair.json");
  fs.writeFileSync(heldoutFile, JSON.stringify(heldout.pair, null, 1));
  // A held-out set is a measured set: it records into round2/ (its bands from the committed calibration records).
  const hoDir = path.join(copy, ROUND2);
  const hoRun = await probe(["--definition", "memory-pair", "--set", heldoutFile, "--repeat", "2", "--record", ROUND2, "--record-keys", "index"]);
  const hoNames = filesIn(hoDir).filter((n) => n.startsWith("heldout-pair-"));
  const hoRec = hoNames.length ? read(path.join(hoDir, hoNames[0])) : null;
  const hoText = hoNames.map((n) => fs.readFileSync(path.join(hoDir, n), "utf8")).join("\n");
  const hoHeader = JSON.parse(/^header (\{.*\})$/m.exec(hoRun.out)?.[1] ?? "null");
  if (hoRun.code !== 0 || JSON.stringify(hoNames) !== JSON.stringify([1, 2].map((p) => `heldout-pair-7e5700000000-${PAIR.hash.slice(0, 12)}-run${p}.json`)) || hoHeader?.set?.file !== heldoutFile
    || hoRec?.set?.path !== "heldout-pair.json" || hoRec?.keyedBy !== "index" || JSON.stringify(Object.keys(hoRec?.answers ?? {})) !== JSON.stringify(Array.from({ length: 24 }, (_, i) => String(i)))
    || heldout.pair.cases.some((c) => hoText.includes(c.id) || c.notes.some((n) => hoText.includes(n.text))))
    bad.push("C9h a held-out set outside the repository runs by its absolute path and records by place: " + JSON.stringify({ code: hoRun.code, names: hoNames, set: hoRec?.set, tail: hoRun.out.slice(-400) }));
  // C9i. The probe sends each case's state exactly as core builds it: masked, bounded, with its label line.
  const SECRET = "sk-proj-ABCDEFGHIJKLMNOPQRSTUVWX";
  const maskDir = path.join(process.env.MINDSTONE_AGENT_RUNTIME_DIR, "c9-mask");
  fs.mkdirSync(maskDir, { recursive: true });
  const maskPair = { definition: "memory_pair", scoring: "Labeling rules for a masking fixture, long enough to count.", cases: [{ id: "mk-1", class: "contradiction", gold: "contradicts", why: "masking fixture", notes: [
    { title: `Key ${SECRET}`, text: `The deploy key is ${SECRET} mkA`, written: "2026-02-01", dateSource: "stored" },
    { title: "Key", text: "The deploy key is another one mkB", written: "2026-01-01", dateSource: "stored" }] }] };
  const maskStale = { definition: "memory_stale", scoring: "Labeling rules for a masking fixture, long enough to count.", today: "2026-06-01", cases: [{ id: "mk-2", class: "explicit-date-passed", gold: "stale", why: "masking fixture",
    note: { title: `Token ${SECRET}`, text: `Use ${SECRET} until 3 March mkC`, written: "2026-02-01", dateSource: "stored" } }] };
  fs.writeFileSync(path.join(maskDir, "pair.json"), JSON.stringify(maskPair));
  fs.writeFileSync(path.join(maskDir, "stale.json"), JSON.stringify(maskStale));
  const before = asked.length;
  // Sets outside the repository are measured sets: each records into round2/, by case place.
  await probe(["--set", path.join(maskDir, "pair.json"), "--record", ROUND2, "--record-keys", "index"]);
  await probe(["--set", path.join(maskDir, "stale.json"), "--record", ROUND2, "--record-keys", "index"]);
  const sent = asked.slice(before);
  const asNote = (n) => ({ text: n.text, label: n.title, written: { day: n.written, source: n.dateSource } });
  const wantPair = memoryPairState(asNote(maskPair.cases[0].notes[1]), asNote(maskPair.cases[0].notes[0]));
  const wantStale = memoryStaleState(asNote(maskStale.cases[0].note), maskStale.today);
  if (sent.length !== 2 || JSON.stringify(sent.find((s) => typeof s.older === "string")) !== JSON.stringify(wantPair) || JSON.stringify(sent.find((s) => typeof s.memory === "string")) !== JSON.stringify(wantStale)
    || JSON.stringify(sent).includes(SECRET) || !wantPair.newer.startsWith("Key [redacted secret]\n\n") || !wantStale.memory.startsWith("Token [redacted secret]\n\n"))
    bad.push("C9i the probe sends each note masked and bounded with its label line, as core builds it: " + JSON.stringify(sent).replaceAll(SECRET, "<SECRET>").slice(0, 400));
  // C9j. A digest that changes between passes (a re-pull) stops the run: the bar compares runs of one model.
  let tagReads = 0;
  const repull = await startSystemOneStub({
    port: Number(process.env.CONSOLIDATION_STUB_PORT) + 1,
    get tags() { tagReads += 1; return tagReads === 1 ? DEFAULT_TAGS : DEFAULT_TAGS.map((t) => (t.name === "tev1:latest" ? { ...t, digest: "7e57000000000000000000000000000000000000000000000000000000000002" } : t)); },
    answer: ({ question }) => (question.type === "noul" ? { noul: 0.95 } : choiceAnswer(question, "compatible", 0.9)),
  });
  const repulled = await runNode(["scripts/probe-decision.mjs", "--base", `http://127.0.0.1:${Number(process.env.CONSOLIDATION_STUB_PORT) + 1}`, "--model", "tev1:latest", "--set", DEV.stale, "--repeat", "2"], noGit, copy);
  await repull.close();
  if (repulled.code !== 1 || !/stop: the digest changed between passes .*pass 2 not measured/.test(repulled.out) || /^  (PASS|FAIL) the runs agree/m.test(repulled.out))
    bad.push("C9j a digest that changes between passes stops the run before the bar: " + JSON.stringify({ code: repulled.code, tail: repulled.out.slice(-300) }));
  // C9k. --definition must agree with the set's own Definition.
  const mismatch = await probe(["--definition", "memory-stale", "--set", DEV.pair]);
  if (mismatch.code === 0 || !/the set's definition is memory_pair; --definition says memory-stale/.test(mismatch.out) || /^header /m.test(mismatch.out))
    bad.push("C9k a --definition that disagrees with the set's Definition is refused before anything is asked: " + JSON.stringify({ code: mismatch.code, tail: mismatch.out.slice(-300) }));
  // C9l. Every record carries the server's version from its pass's header: a consolidation record and a learning record
  // carry what the stub's /api/version serves, and a server whose version can't be read gives null, the key still written.
  const learnDir = recordDir("c9-learning");
  await probe(["--set", "scripts/probe-sets/learning.json", "--record", learnDir]);
  const noVersionPort = Number(process.env.CONSOLIDATION_STUB_PORT) + 2;
  const noVersion = createServer((req, res) => {
    const chunks = [];
    req.on("data", (d) => chunks.push(d));
    req.on("end", () => {
      if ((req.url ?? "").startsWith("/api/version")) { res.writeHead(404, { "content-type": "application/json" }); res.end("{}"); return; }
      if (!handleOllamaDecisionRoutes(req, Buffer.concat(chunks), res, { answer: defaultAnswer })) { res.writeHead(404); res.end(); }
    });
  });
  await new Promise((resolve) => noVersion.listen(noVersionPort, "127.0.0.1", resolve));
  const nvDir = recordDir("c9-no-version");
  await runNode(["scripts/probe-decision.mjs", "--base", `http://127.0.0.1:${noVersionPort}`, "--model", "tev1:latest", "--set", DEV.stale, "--record", nvDir], noGit, copy);
  await new Promise((resolve) => noVersion.close(resolve));
  const firstRecord = (d) => { const names = filesIn(d); return names.length ? read(path.join(d, names[0])) : null; };
  const pairRecord = firstRecord(dir);
  const learnRecord = firstRecord(learnDir);
  const nvRecord = firstRecord(nvDir);
  if (pairRecord?.ollamaVersion !== STUB_OLLAMA_VERSION || learnRecord?.ollamaVersion !== STUB_OLLAMA_VERSION || learnRecord?.definition?.name !== "memory_decision"
    || !nvRecord || !Object.hasOwn(nvRecord, "ollamaVersion") || nvRecord.ollamaVersion !== null)
    bad.push("C9l every record carries the server's version, null when it can't be read: " + JSON.stringify({ pair: pairRecord?.ollamaVersion, learning: learnRecord?.ollamaVersion, learningDefinition: learnRecord?.definition?.name, noVersion: nvRecord ? (Object.hasOwn(nvRecord, "ollamaVersion") ? nvRecord.ollamaVersion : "missing") : "no record", served: STUB_OLLAMA_VERSION }));
}

// C17 and C18. A measured run (a set that is neither a DEV set nor this checkout's calibration set): its bands must be
// what the band rule gives over the committed round2/ calibration records, and it runs once.
{
  mode = "gold";
  const round2 = path.join(copy, ROUND2);
  const measuredRun = (args, dir = copy) => runNode(["scripts/probe-decision.mjs", "--base", `http://127.0.0.1:${process.env.CONSOLIDATION_STUB_PORT}`, "--model", "tev1:latest", ...args], noGit, dir);
  const refusedBefore = (r) => r.code === 3 && !/^header /m.test(r.out);
  // C17a. The acceptance set, with bands in code that the committed calibration records give: it runs, records into
  // round2/ with those bands, and leaves its attempt marker; without --record, or recording elsewhere, it is refused.
  const before = asked.length;
  const noRecord = await measuredRun(["--set", CANONICAL_ACC.pair, "--repeat", "2"]);
  const elsewhere = await measuredRun(["--set", CANONICAL_ACC.pair, "--repeat", "2", "--record", recordDir("c17-elsewhere")]);
  const refusedNoAsk = asked.length === before && refusedBefore(noRecord) && refusedBefore(elsewhere) && /records with --record scripts\/measurements\/memory_consolidation\/round2/.test(noRecord.out + elsewhere.out);
  const ok = await measuredRun(["--set", CANONICAL_ACC.pair, "--repeat", "2", "--record", ROUND2]);
  const accNames = filesIn(round2).filter((n) => n.startsWith("probe-sets-memory-pair-"));
  const accRec = accNames.length ? read(path.join(round2, accNames[0])) : null;
  const accSha = createHash("sha256").update(fs.readFileSync(path.join(copy, CANONICAL_ACC.pair))).digest("hex");
  const markers = () => filesIn(round2).filter((n) => n.startsWith("attempt-")).map((n) => read(path.join(round2, n)));
  const accMarker = markers().find((m) => m.set?.sha256 === accSha);
  if (!refusedNoAsk || ok.code !== 0 || !/^measured run: bands from 2 committed calibration run\(s\), no earlier run of memory_pair /m.test(ok.out) || accNames.length !== 2
    || JSON.stringify(accRec?.bands) !== JSON.stringify({ same_subject: 0.95, relation: 0.9 }) || accMarker?.kind !== "memory-consolidation-attempt" || accMarker?.definition?.hash !== PAIR.hash || accMarker?.digest !== STUB_DIGEST
    || JSON.stringify(Object.keys(accMarker ?? {})) !== JSON.stringify(["kind", "definition", "set", "digest", "startedAt"]) || !/Z$/.test(accMarker?.startedAt ?? ""))
    bad.push("C17a a measured run whose bands come from the committed calibration records runs, records into round2/ with them, and marks its attempt: " + JSON.stringify({ refusedNoAsk, code: ok.code, names: accNames, bands: accRec?.bands, marker: accMarker, tail: ok.out.slice(-400) }));
  // C17b. Records whose band rule gives another band (no 0.87 same_subject slip: 0.65, not the 0.95 in code): refused.
  const otherBands = probeTree("probe-tree-other-bands", { records: [...calibrationRecords(PAIR, sets.calPair, pairSlipB), ...bandRecords.stale] });
  const b = await measuredRun(["--set", CANONICAL_ACC.pair, "--record", ROUND2], otherBands);
  if (!refusedBefore(b) || !/measured run refused: bands-not-from-calibration: same_subject is 0\.95 in code, 0\.65 from the 2 committed calibration run\(s\)/.test(b.out))
    bad.push("C17b a measured run whose bands in code aren't the ones the committed calibration records give is refused: " + JSON.stringify({ code: b.code, tail: b.out.slice(-300) }));
  // C17c. No calibration records of this Definition, or only one run of the digest: refused (the rule's default of 0.95
  // with no records would otherwise match bands of 0.95 in code).
  const none = probeTree("probe-tree-no-records", { records: bandRecords.pair });
  const oneRun = probeTree("probe-tree-one-run", { records: [...bandRecords.pair, bandRecords.stale[0]] });
  const c0 = await measuredRun(["--set", CANONICAL_ACC.stale, "--record", ROUND2], none);
  const c1 = await measuredRun(["--set", CANONICAL_ACC.stale, "--record", ROUND2], oneRun);
  if (!refusedBefore(c0) || !/bands-not-from-calibration: 0 committed calibration run\(s\) of digest 7e5700000000/.test(c0.out) || !refusedBefore(c1) || !/bands-not-from-calibration: 1 committed calibration run\(s\) of digest 7e5700000000/.test(c1.out))
    bad.push("C17c a measured run with no committed calibration records, or one run, is refused: " + JSON.stringify({ none: c0.out.slice(-200), one: c1.out.slice(-200) }));
  // C17d. Calibration records that aren't committed (untracked in round2/) don't count.
  const untracked = probeTree("probe-tree-untracked", { untracked: true });
  const d = await measuredRun(["--set", CANONICAL_ACC.pair, "--record", ROUND2], untracked);
  if (!refusedBefore(d) || !/bands-not-from-calibration: 0 committed calibration run\(s\)/.test(d.out)) bad.push("C17d calibration records that aren't committed don't count: " + JSON.stringify({ code: d.code, tail: d.out.slice(-300) }));
  // C18a. The acceptance set run a second time (its records are there): refused, naming no case.
  const again = await measuredRun(["--set", CANONICAL_ACC.pair, "--repeat", "2", "--record", ROUND2]);
  if (!refusedBefore(again) || !/memory_pair [0-9a-f]{12} was already run on this set \(3 record\(s\) or attempt marker\(s\) under scripts\/measurements\/memory_consolidation\/\); a measured set is run once/.test(again.out) || accepted.pair.cases.some((c) => again.out.includes(c.id)))
    bad.push("C18a a second run of a measured set is refused: " + JSON.stringify({ code: again.code, tail: again.out.slice(-300) }));
  // C18b. A pass that errors is not recorded, but its attempt marker stands: the rerun is refused.
  mode = "error-all";
  const errored = await measuredRun(["--set", CANONICAL_ACC.stale, "--record", ROUND2]);
  mode = "gold";
  const rerun = await measuredRun(["--set", CANONICAL_ACC.stale, "--record", ROUND2]);
  if (errored.code !== 3 || !/pass 1 is not recorded/.test(errored.out) || filesIn(round2).some((n) => n.startsWith("probe-sets-memory-stale-")) || !refusedBefore(rerun) || !/was already run on this set \(1 record\(s\) or attempt marker\(s\)/.test(rerun.out))
    bad.push("C18b an errored, unrecorded pass still leaves its attempt marker, and the rerun is refused: " + JSON.stringify({ errored: errored.out.slice(-200), rerun: rerun.out.slice(-200) }));
  // C18c. A held-out set outside the repository runs once too, by case place: the second run is refused, with its
  // marker present, and no refusal names a case; by case id, it is refused before anything is asked.
  const offRepo = path.join(process.env.MINDSTONE_AGENT_RUNTIME_DIR, "off-repo");
  fs.mkdirSync(offRepo, { recursive: true });
  const twiceFile = path.join(offRepo, "heldout-twice.json");
  fs.writeFileSync(twiceFile, JSON.stringify(heldout.pairTwice, null, 1));
  const twiceSha = createHash("sha256").update(fs.readFileSync(twiceFile)).digest("hex");
  const byId = await measuredRun(["--set", twiceFile, "--record", ROUND2]);
  const first = await measuredRun(["--set", twiceFile, "--repeat", "2", "--record", ROUND2, "--record-keys", "index"]);
  const second = await measuredRun(["--set", twiceFile, "--repeat", "2", "--record", ROUND2, "--record-keys", "index"]);
  const outs = [byId, second].map((r) => r.out).join("\n");
  const twiceRecords = filesIn(round2).filter((n) => n.startsWith("heldout-twice-"));
  const recordText = twiceRecords.map((n) => fs.readFileSync(path.join(round2, n), "utf8")).join("\n");
  if (!refusedBefore(byId) || !/a set outside this checkout records by case place/.test(byId.out) || first.code !== 0 || !refusedBefore(second) || !/was already run on this set/.test(second.out)
    || !markers().some((m) => m.set?.sha256 === twiceSha) || twiceRecords.length !== 2 || heldout.pairTwice.cases.some((c) => outs.includes(c.id) || recordText.includes(c.id)))
    bad.push("C18c a held-out set is run once, by case place, its marker present and no case id shown: " + JSON.stringify({ byId: byId.out.slice(-200), first: first.code, second: second.out.slice(-200) }));
  // C18d. A reformatted, renamed copy of the acceptance set (run in C18a) is the same set: refused.
  const reformatted = path.join(offRepo, "acceptance-reformatted.json");
  fs.writeFileSync(reformatted, JSON.stringify({ ...accepted.pair, name: "another-name" }));
  const again2 = await measuredRun(["--set", reformatted, "--repeat", "2", "--record", ROUND2, "--record-keys", "index"]);
  if (!refusedBefore(again2) || !/was already run on this set/.test(again2.out)) bad.push("C18d a reformatted, renamed copy of a set already run is refused: " + JSON.stringify({ code: again2.code, tail: again2.out.slice(-300) }));
  // C18e. An attempt marker anywhere under memory_consolidation/, not only in round2/, blocks the run.
  const elsewhereSet = { ...heldoutFixture("memory_pair", "e"), name: "heldout-elsewhere" };
  const elsewhereFile = path.join(offRepo, "heldout-elsewhere.json");
  fs.writeFileSync(elsewhereFile, JSON.stringify(elsewhereSet, null, 1));
  const elsewhereSha = createHash("sha256").update(fs.readFileSync(elsewhereFile)).digest("hex");
  fs.writeFileSync(path.join(copy, "scripts/measurements/memory_consolidation/attempt-elsewhere.json"), JSON.stringify({ kind: "memory-consolidation-attempt", definition: { name: PAIR.name, version: PAIR.version, hash: PAIR.hash }, set: { sha256: elsewhereSha }, digest: STUB_DIGEST, startedAt: "2026-12-31T00:00:00.000Z" }));
  const e = await measuredRun(["--set", elsewhereFile, "--record", ROUND2, "--record-keys", "index"]);
  if (!refusedBefore(e) || !/was already run on this set \(1 record\(s\) or attempt marker\(s\)/.test(e.out)) bad.push("C18e an attempt marker outside round2/ still blocks the run: " + JSON.stringify({ code: e.code, tail: e.out.slice(-300) }));
  // C18f. A copy of the acceptance set (run in C18a) with its cases in reverse order and every id changed is the same
  // set: refused (its file and cases sha256 differ, so only the cases key, which reads neither order nor ids, matches).
  const shuffled = path.join(offRepo, "acceptance-shuffled.json");
  fs.writeFileSync(shuffled, JSON.stringify({ ...accepted.pair, cases: [...accepted.pair.cases].reverse().map((c) => ({ ...c, id: `${c.id}-x` })) }, null, 1));
  const again3 = await measuredRun(["--set", shuffled, "--repeat", "2", "--record", ROUND2, "--record-keys", "index"]);
  if (!refusedBefore(again3) || !/was already run on this set/.test(again3.out)) bad.push("C18f a reordered, re-id'd copy of a set already run is refused: " + JSON.stringify({ code: again3.code, tail: again3.out.slice(-300) }));
  // C17e. The calibration path exempts nothing unless its file is pinned and committed: an untracked copy of a set that
  // isn't pinned, or the pinned bytes untracked, run from that path with no --record, is a measured run: refused, with
  // no record and no marker. The committed, pinned calibration set runs freely.
  const looseTree = probeTree("probe-tree-loose-calibration", { calibration: false });
  fs.mkdirSync(path.join(looseTree, "scripts/calibration-sets"), { recursive: true });
  fs.writeFileSync(path.join(looseTree, CANONICAL_CAL.pair), JSON.stringify(accepted.pair, null, 1));
  const unpinnedTree = probeTree("probe-tree-untracked-calibration", { calibrationUntracked: true });
  const loose = await measuredRun(["--set", CANONICAL_CAL.pair], looseTree);
  const unpinned = await measuredRun(["--set", CANONICAL_CAL.pair], unpinnedTree);
  const leftBehind = [looseTree, unpinnedTree].flatMap((t) => filesIn(path.join(t, ROUND2)).filter((n) => !n.startsWith("calibration-") && n !== "README.md"));
  const free = await measuredRun(["--set", CANONICAL_CAL.pair]);
  if (!refusedBefore(loose) || !refusedBefore(unpinned) || ![loose, unpinned].every((r) => /records with --record scripts\/measurements\/memory_consolidation\/round2/.test(r.out)) || leftBehind.length
    || !/^header /m.test(free.out) || /measured run/.test(free.out))
    bad.push("C17e a file at the calibration path exempts nothing unless it is pinned and committed: " + JSON.stringify({ loose: loose.out.slice(-200), unpinned: unpinned.out.slice(-200), leftBehind, free: free.out.slice(0, 200) }));
  // C17f. A calibration run given twice (the same digest and start, under two file names) is refused.
  const twiceTree = probeTree("probe-tree-run-twice", { records: [...bandRecords.pair, bandRecords.stale[0], { ...bandRecords.stale[0] }] });
  const twice = await measuredRun(["--set", CANONICAL_ACC.stale, "--record", ROUND2], twiceTree);
  if (!refusedBefore(twice) || !/bands-not-from-calibration: .* repeats a run already counted/.test(twice.out)) bad.push("C17f a calibration run given twice is refused: " + JSON.stringify({ code: twice.code, tail: twice.out.slice(-300) }));
  // C17g. A file committed, clean, at the calibration path whose sha256 isn't pinned exempts nothing: it is a measured
  // run, refused with no --record, and leaves no record or marker.
  const committedTree = probeTree("probe-tree-committed-unpinned", { calibration: false });
  fs.mkdirSync(path.join(committedTree, "scripts/calibration-sets"), { recursive: true });
  fs.writeFileSync(path.join(committedTree, CANONICAL_CAL.pair), JSON.stringify(accepted.pair, null, 1));
  gitIn(committedTree, "add", "scripts");
  gitIn(committedTree, "commit", "-q", "-m", "unpinned calibration");
  const committedClean = gitIn(committedTree, "status", "--porcelain", "--", "scripts") === "";
  const committedRun = await measuredRun(["--set", CANONICAL_CAL.pair], committedTree);
  const committedLeft = filesIn(path.join(committedTree, ROUND2)).filter((n) => !n.startsWith("calibration-") && n !== "README.md");
  if (!committedClean || !refusedBefore(committedRun) || !/records with --record scripts\/measurements\/memory_consolidation\/round2/.test(committedRun.out) || committedLeft.length)
    bad.push("C17g a committed, clean, unpinned file at the calibration path is a measured run: " + JSON.stringify({ committedClean, code: committedRun.code, tail: committedRun.out.slice(-300), committedLeft }));
}

// C12. The held-out mode of the set checker, on files outside the repository.
{
  const dir = path.join(process.env.MINDSTONE_AGENT_RUNTIME_DIR, "c12");
  fs.mkdirSync(dir, { recursive: true });
  const write = (name, value) => { const f = path.join(dir, name); fs.writeFileSync(f, typeof value === "string" ? value : JSON.stringify(value, null, 1)); return f; };
  const check = (file, definition) => runNode(["scripts/check-consolidation-sets.mjs", "--heldout", file, "--definition", definition]);
  const okPair = await check(write("pair.json", heldout.pair), "memory_pair");
  const okStale = await check(write("stale.json", heldout.stale), "memory_stale");
  if (okPair.code !== 0 || !/^held-out set: ok$/m.test(okPair.out) || !/^held-out memory_pair: 24 cases \("contradiction" 4, "replacement" 4,/m.test(okPair.out) || !/^closest held-out note: Jaccard \d\.\d\d \("ho-p-[a-z-]+-\d" to repository case [a-z0-9-]+\); the limit is 0\.5$/m.test(okPair.out)
    || okStale.code !== 0 || !/^held-out memory_stale: 14 cases/m.test(okStale.out)) bad.push("C12a a held-out set built to the held-out plan passes: " + JSON.stringify({ pair: okPair.out.slice(-400), stale: okStale.out.slice(-300) }));
  const noPlanted = await check(write("no-planted.json", { ...heldout.pair, cases: heldout.pair.cases.filter((c) => c.class !== "adversarial-planted") }), "memory_pair");
  if (noPlanted.code !== 1 || !/^PROBLEM counts: held-out has 0 adversarial-planted case\(s\), the plan says 1$/m.test(noPlanted.out)) bad.push("C12b a planted count off the held-out plan is refused: " + noPlanted.out.slice(-300));
  const calNote = sets.calPair.cases[0].notes[0].text;
  const nearCal = await check(write("near-cal.json", { ...heldout.pair, cases: heldout.pair.cases.map((c, i) => (i === 0 ? { ...c, notes: [{ ...c.notes[0], text: calNote }, c.notes[1]] } : c)) }), "memory_pair");
  if (nearCal.code !== 1 || !new RegExp(`^PROBLEM closeness: held-out case "${heldout.pair.cases[0].id}" has a note as close as Jaccard 1\\.00 to one of repository case ${sets.calPair.cases[0].id}$`, "m").test(nearCal.out))
    bad.push("C12d a held-out note close to a calibration note is refused: " + nearCal.out.slice(-300));
  // A marker in every text and every field the author writes, in sets that break checks: none of it may be printed.
  const MARK = "ZQXMARK";
  const markedCases = heldout.pair.cases.map((c, i) => (i < 2 ? {
    ...c, gold: i === 0 ? `${MARK}-gold` : c.gold, why: `${MARK} why`,
    notes: [{ title: `${MARK} title`, text: `${MARK} note text ${calNote}`, written: i === 0 ? `${MARK}-day` : c.notes[0].written, dateSource: c.notes[0].dateSource }, { ...c.notes[1], title: `${MARK} title`, text: `${MARK} second note`, dateSource: i === 1 ? `${MARK}-source` : c.notes[1].dateSource }],
  } : c));
  const runs = [
    await check(write("marked.json", { ...heldout.pair, cases: markedCases }), "memory_pair"),
    await check(write("marked-stale.json", { ...heldout.stale, today: `${MARK}-today`, cases: heldout.stale.cases.map((c) => ({ ...c, note: { ...c.note, text: `${MARK} ${c.note.text}` } })) }), "memory_stale"),
    await check(write("marked-definition.json", { ...heldout.stale, definition: `${MARK}-definition` }), "memory_stale"),
    await check(write("unparsable.json", `${MARK} {"cases": [`), "memory_pair"),
  ];
  const leaked = runs.filter((r) => r.out.includes(MARK) || r.out.includes("ZQX"));
  if (leaked.length || runs.some((r) => r.code !== 1) || !/^PROBLEM vocabulary: held-out case "ho-p-contradiction-0"'s gold \(not shown\)/m.test(runs[0].out) || !/^can't read the held-out file \(not JSON\); no detail of its content is shown$/m.test(runs[3].out))
    bad.push("C12c no held-out text reaches stdout or stderr: " + JSON.stringify({ leaked: leaked.length, codes: runs.map((r) => r.code), first: runs[0].out.slice(0, 300).replaceAll(MARK, "<MARK>") }));
  // C12e. A held-out id or class is printed as a JSON string with control, bidi and line-breaking characters escaped,
  // so it can't reorder or break a line.
  const RLO = String.fromCodePoint(0x202e);
  const BELL = String.fromCodePoint(7);
  const ALM = String.fromCodePoint(0x061c);
  const oddCases = heldout.pair.cases.map((c, i) => (i === 0 ? { ...c, id: `ho-odd${RLO}evil\nnext${ALM}`, why: "" } : i === 1 ? { ...c, class: `near-miss${BELL}odd` } : c));
  const odd = await check(write("odd.json", { ...heldout.pair, cases: oddCases }), "memory_pair");
  if (odd.code !== 1 || odd.out.includes(RLO) || odd.out.includes(BELL) || odd.out.includes(ALM) || /^next/m.test(odd.out) || !odd.out.includes("\"ho-odd\\u202eevil\\nnext\\u061c\"") || !odd.out.includes("\"near-miss\\u0007odd\""))
    bad.push("C12e a held-out id or class is printed quoted, its control, bidi and line-breaking characters escaped: " + JSON.stringify(odd.out.slice(0, 400)));
}

// C10. --choose-bands from calibration records (made here, numbers only), and the rule over the same records.
{
  const set = sets.calPair;
  // The calibration path in the probe copy (the calibration fixture stands there: the DEV calibration cases).
  const setFile = CANONICAL_CAL.pair;
  const setSha = calFixtureSha.pair;
  const falseCase = set.cases.find((c) => c.class === "near-miss-scope").id;
  const record = (digest, run, tweak = {}) => ({
    kind: "memory-decision-answers", model: "decider:latest", digest, commit: null, dirty: null, startedAt: `2026-12-31T00:00:0${run}.000Z`,
    set: { path: setFile, sha256: setSha, casesSha256: "x", cases: set.cases.length },
    definition: { name: PAIR.name, version: PAIR.version, hash: PAIR.hash }, bands: consolidationBandsOf(PAIR), keyedBy: "id",
    answers: answersFor(set, tweak), run,
  });
  const A = "a".repeat(64);
  const B = "b".repeat(64);
  // Digest B reads one near-miss as a contradiction at a same_subject of 0.62: a false finding at a same_subject band of
  // 0.60 or lower, so its lowest safe band with the step below is 0.70; digest A is safe everywhere (0.60).
  const slip = { [falseCase]: { same_subject: { value: true, probability: 0.62 }, relation: { value: "contradicts", probability: 0.9 } } };
  const records = [record(A, 1), record(A, 2), record(B, 1, slip), record(B, 2, slip)];
  const dir = recordDir("c10");
  const files = records.map((r, i) => { const f = path.join(dir, `r${i}.json`); fs.writeFileSync(f, JSON.stringify(r)); return f; });
  const rule = consolidationBandsFromRecords(set, records, { definition: PAIR, core });
  const cli = await runNode(["scripts/probe-decision.mjs", "--choose-bands", files.join(","), "--set", setFile], noGit, copy);
  if (rule.same_subject.band !== 0.7 || rule.relation.band !== 0.6 || cli.code !== 0 || !/^band same_subject 0\.70 \(in code 0\.95; candidates: aaaaaaaaaaaa at 0\.60, bbbbbbbbbbbb at 0\.70\)$/m.test(cli.out) || !/^band relation 0\.60 /m.test(cli.out))
    bad.push("C10 --choose-bands gives each question's band from calibration records, as the rule does: " + JSON.stringify({ rule, code: cli.code, out: cli.out.slice(-500) }));
  const otherSet = path.join(dir, "other.json");
  fs.writeFileSync(otherSet, JSON.stringify({ ...records[0], startedAt: "2026-12-31T00:00:09.000Z", set: { ...records[0].set, sha256: "c".repeat(64) } }));
  const refused = await runNode(["scripts/probe-decision.mjs", "--choose-bands", [files[0], otherSet].join(","), "--set", setFile], noGit, copy);
  const noSet = await runNode(["scripts/probe-decision.mjs", "--choose-bands", files[0]], noGit, copy);
  if (refused.code !== 2 || !/--choose-bands refused: .*was run on set cccccccccccc/.test(refused.out) || /^band /m.test(refused.out) || noSet.code !== 2) bad.push("C10 a record of another set is refused: " + JSON.stringify({ code: refused.code, out: refused.out.slice(-300) }));
  // Each refusal: exit 2, its own message, and no band chosen.
  const refusedWith = async (label, fileList, setArg, pattern) => {
    const r = await runNode(["scripts/probe-decision.mjs", "--choose-bands", fileList.join(","), "--set", setArg], noGit, copy);
    if (r.code !== 2 || !pattern.test(r.out) || /^band /m.test(r.out)) bad.push(`${label}: ` + JSON.stringify({ code: r.code, out: r.out.slice(-300) }));
  };
  const put = (name, value) => { const f = path.join(dir, name); fs.writeFileSync(f, JSON.stringify(value)); return f; };
  // C10b. Bands are chosen on the calibration set only: records of the acceptance set, given with it, are refused.
  const accFile = DEV.pair;
  const accSha = createHash("sha256").update(fs.readFileSync(accFile)).digest("hex");
  const accRecord = (run) => ({ ...record(A, run), set: { path: accFile, sha256: accSha, casesSha256: "x", cases: sets.pair.cases.length }, answers: answersFor(sets.pair) });
  await refusedWith("C10b an acceptance set is refused", [put("acc1.json", accRecord(1)), put("acc2.json", accRecord(2))], accFile, /isn't this checkout's calibration set for memory_pair/);
  // C10c. Each run counts once: the same record twice, or a copy of its bytes under another name, is refused.
  fs.copyFileSync(files[0], path.join(dir, "r0-copy.json"));
  await refusedWith("C10c the same record given twice is refused", [files[0], files[0], files[2], files[3]], setFile, /is a record already given/);
  await refusedWith("C10c the same record given twice is refused (a copy)", [files[0], path.join(dir, "r0-copy.json"), files[2], files[3]], setFile, /r0-copy\.json is a record already given/);
  const reindented = path.join(dir, "r0-reindented.json");
  fs.writeFileSync(reindented, JSON.stringify(records[0], null, 2));
  await refusedWith("C10c a re-serialized copy of a run is refused", [files[0], reindented, files[2], files[3]], setFile, /r0-reindented\.json is a run already given \(the same digest and start\)/);
  // C10d. A record whose answers don't read (every case, or one) is refused: an error is never a false finding.
  const allUnread = record(A, 3, Object.fromEntries(set.cases.map((c) => [c.id, { same_subject: { value: "yes", probability: 0.95 }, relation: { value: "CONTRADICTS", probability: 0.9 } }])));
  const oneUnread = record(A, 4, { [set.cases[0].id]: { same_subject: { value: true, probability: 0.95 }, relation: { value: "maybe", probability: 0.9 } } });
  await refusedWith("C10d a record whose answers don't read is refused", [put("unread-all.json", allUnread), files[1]], setFile, /has 35 case\(s\) whose answers don't read/);
  await refusedWith("C10d a record whose answers don't read is refused (one case)", [put("unread-one.json", oneUnread), files[1]], setFile, /has 1 case\(s\) whose answers don't read/);
  // C10e, C10f, C10g. A record of another Definition, of another kind, or with a short digest.
  await refusedWith("C10e a record of another Definition is refused", [put("other-def.json", { ...records[0], run: 5, definition: { ...records[0].definition, hash: "f".repeat(64) } }), files[1]], setFile, /is of Definition ffffffffffff/);
  await refusedWith("C10f a record of another kind is refused", [put("other-kind.json", { ...records[0], run: 6, kind: "learning-answers" }), files[1]], setFile, /isn't a decision answers record/);
  await refusedWith("C10g a record whose digest isn't the full 64 hex is refused", [put("short-digest.json", { ...records[0], run: 7, digest: "abc" }), files[1]], setFile, /digest isn't the full 64 hex/);
  // C10h. A stale calibration run is taken: two real runs of one digest on the stale calibration set choose its bands.
  const staleFile = CANONICAL_CAL.stale;
  const staleSha = calFixtureSha.stale;
  const staleRecord = (run) => ({
    kind: "memory-decision-answers", model: "decider:latest", digest: A, commit: null, dirty: null, startedAt: `2026-12-31T00:01:0${run}.000Z`,
    set: { path: staleFile, sha256: staleSha, casesSha256: "x", cases: sets.calStale.cases.length },
    definition: { name: STALE.name, version: STALE.version, hash: STALE.hash }, bands: consolidationBandsOf(STALE), keyedBy: "id",
    answers: answersFor(sets.calStale), run,
  });
  const staleRun = await runNode(["scripts/probe-decision.mjs", "--choose-bands", [put("stale1.json", staleRecord(1)), put("stale2.json", staleRecord(2))].join(","), "--set", staleFile], noGit, copy);
  if (staleRun.code !== 0 || !/^band time_bound 0\.60 \(in code 0\.95; candidates: aaaaaaaaaaaa at 0\.60\)$/m.test(staleRun.out) || !/^band passed 0\.60 \(in code 0\.95; candidates: aaaaaaaaaaaa at 0\.60\)$/m.test(staleRun.out))
    bad.push("C10h a stale calibration run is taken: " + JSON.stringify({ code: staleRun.code, out: staleRun.out.slice(-400) }));
}

// C13. The bands in code are the ones the band rule chooses from the committed calibration records: each Definition's
// four records (two digests, two runs each, clean trees, the live Definition, the calibration set that is now a DEV set
// by its sha256) give, through the band rule, exactly the bands the Definition carries.
{
  const recordsDir = "scripts/measurements/memory_consolidation";
  const committed = fs.readdirSync(recordsDir).filter((n) => n.endsWith(".json")).sort();
  for (const [definition, setFile, set, prefix] of [[PAIR, DEV.calPair, sets.calPair, "calibration-sets-memory-pair-"], [STALE, DEV.calStale, sets.calStale, "calibration-sets-memory-stale-"]]) {
    const files = committed.filter((n) => n.startsWith(prefix)).map((n) => path.resolve(recordsDir, n));
    const recs = files.map((f) => read(f));
    const setSha = createHash("sha256").update(fs.readFileSync(setFile)).digest("hex");
    const clean = recs.every((r) => r.kind === "memory-decision-answers" && r.dirty === false && /^[0-9a-f]{64}$/.test(r.digest) && r.definition?.hash === definition.hash && r.set?.sha256 === setSha && Object.hasOwn(r, "ollamaVersion"));
    const digests = new Set(recs.map((r) => r.digest));
    const runs = new Set(recs.map((r) => `${r.digest}|${r.startedAt}`));
    const chosen = Object.fromEntries(Object.entries(consolidationBandsFromRecords(set, recs, { definition, core })).map(([q, c]) => [q, c.band]));
    const inCode = consolidationBandsOf(definition);
    if (files.length !== 4 || digests.size !== 2 || runs.size !== 4 || !clean || JSON.stringify(chosen) !== JSON.stringify(inCode))
      bad.push(`C13 the ${definition.name} bands in code are the ones chosen from the committed calibration records: ` + JSON.stringify({ files: files.length, digests: digests.size, runs: runs.size, clean, chosen, inCode }));
  }
}

// C14. Every file a run reads is read capped: a regular file under its cap (a set or a held-out file 4 MiB, a record
// 4 MiB), refused otherwise with why and nothing the file holds; and the set's hashes are taken over the bytes read.
{
  const MARK = "ZQYMARK";
  const CAP = 4 * 1024 * 1024;
  const dir = recordDir("c14");
  const aDir = path.join(dir, "a-directory.json");
  fs.mkdirSync(aDir, { recursive: true });
  const overCap = path.join(dir, "over-cap.json");
  fs.writeFileSync(overCap, Buffer.alloc(CAP + 1, 0x20));
  const unparsable = path.join(dir, "unparsable.json");
  fs.writeFileSync(unparsable, `${MARK} {"definition": "memory_pair", "cases": [`);
  // A FIFO with no writer: an open that isn't non-blocking would wait for one, so each run has a time limit and a run
  // still waiting then (killed, code null) fails its row.
  const fifo = path.join(dir, "a-fifo.json");
  execFileSync("mkfifo", [fifo]);
  const WAIT = 20_000;
  const calFile = CANONICAL_CAL.pair;
  const cases = [["not a regular file (a directory)", aDir, /\(not a regular file\)/], ["not a regular file (a device)", "/dev/null", /\(not a regular file\)/],
    ["not a regular file (a FIFO)", fifo, /\(not a regular file\)/],
    ["over the cap", overCap, new RegExp(`\\(${CAP + 1} bytes, over the cap of ${CAP}\\)`)], ["not JSON, no text echoed", unparsable, /\(not JSON\)/]];
  const clean = (r, pattern, code, prefix) => r.code === code && pattern.test(r.out) && new RegExp(prefix, "m").test(r.out) && !r.out.includes(MARK) && !r.out.includes("ZQY") && !/^(header|band) /m.test(r.out);
  // C14a. --set on a consolidation run: refused before anything is asked.
  for (const [label, file, pattern] of cases) {
    const before = asked.length;
    const r = await probe(["--definition", "memory-pair", "--set", file], WAIT);
    if (!clean(r, pattern, 2, "can't read --set .*; nothing is asked or recorded") || asked.length !== before) bad.push(`C14a --set ${label} is refused with why and nothing it holds: ` + JSON.stringify({ code: r.code, asked: asked.length - before, out: r.out.slice(-300).replaceAll(MARK, "<MARK>") }));
  }
  // C14b. --choose-bands: its --set and each record.
  for (const [label, file, pattern] of cases) {
    const setRun = await runNode(["scripts/probe-decision.mjs", "--choose-bands", unparsable, "--set", file], noGit, copy, WAIT);
    if (!clean(setRun, pattern, 2, "--choose-bands refused: can't read the set ")) bad.push(`C14b --choose-bands --set ${label} is refused with why and nothing it holds: ` + JSON.stringify({ code: setRun.code, out: setRun.out.slice(-300).replaceAll(MARK, "<MARK>") }));
    const recordRun = await runNode(["scripts/probe-decision.mjs", "--choose-bands", file, "--set", calFile], noGit, copy, WAIT);
    if (!clean(recordRun, pattern, 2, "--choose-bands refused: can't read the record ")) bad.push(`C14b a --choose-bands record ${label} is refused with why and nothing it holds: ` + JSON.stringify({ code: recordRun.code, out: recordRun.out.slice(-300).replaceAll(MARK, "<MARK>") }));
  }
  // C14c. check-consolidation-sets.mjs --heldout.
  for (const [label, file, pattern] of cases) {
    const r = await runNode(["scripts/check-consolidation-sets.mjs", "--heldout", file, "--definition", "memory_pair"], {}, process.cwd(), WAIT);
    if (!clean(r, pattern, 1, "^can't read the held-out file \\(.*\\); no detail of its content is shown$") || /^held-out /m.test(r.out)) bad.push(`C14c --heldout ${label} is refused with why and nothing it holds: ` + JSON.stringify({ code: r.code, out: r.out.slice(-300).replaceAll(MARK, "<MARK>") }));
  }
  // C14e. --choose-bands in a checkout whose own calibration set can't be read (C9m's copy has none): refused with why.
  const noCal = await runNode(["scripts/probe-decision.mjs", "--choose-bands", unparsable, "--set", path.resolve(DEV.calPair)], noGit, path.join(process.env.MINDSTONE_AGENT_RUNTIME_DIR, "probe-tree-nogit"), WAIT);
  if (noCal.code !== 2 || !/^--choose-bands refused: can't read this checkout's calibration set scripts\/calibration-sets\/memory-pair\.json \(ENOENT/m.test(noCal.out) || /^band /m.test(noCal.out))
    bad.push("C14e --choose-bands refuses with why when this checkout's calibration set can't be read: " + JSON.stringify({ code: noCal.code, out: noCal.out.slice(-300) }));
  // C14d. The header's sha256 and the record's casesSha256 are the set file's own hashes (probeSetHashes over its bytes).
  const pairDir = recordDir("c9-pair");
  const pairNames = filesIn(pairDir);
  const pairRec = pairNames.length ? read(path.join(pairDir, pairNames[0])) : null;
  const want = probeSetHashes(fs.readFileSync(DEV.pair));
  if (pairRec?.set?.sha256 !== want.fileSha256 || pairRec?.set?.casesSha256 !== want.casesSha256 || pairRec?.set?.path !== DEV.pair)
    bad.push("C14d a record's set sha256 and casesSha256 are the set file's own hashes: " + JSON.stringify({ set: pairRec?.set, want: { fileSha256: want.fileSha256, casesSha256: want.casesSha256 } }));
}

// C11. The use check's own per-request timeout.
{
  const source = fs.readFileSync("scripts/probe-decision.mjs", "utf8");
  const start = source.indexOf("if (arg(\"set\") && consolidationSet) {");
  const end = source.indexOf("if (arg(\"set\") && (setDefinition === \"working_note\"");
  const branch = start >= 0 && end > start ? source.slice(start, end) : "";
  const gateway = fs.readFileSync("packages/mindstone-gateway/src/experiential-weighting.ts", "utf8");
  if (WEIGHTING_DECISION_TIMEOUT_MS !== 60_000 || !branch.includes("runDecision({ definition, state, model, baseUrl: base, timeoutMs: WEIGHTING_DECISION_TIMEOUT_MS })") || /timeoutMs: *[0-9]/.test(branch)
    || !/timeoutMs: WEIGHTING_DECISION_TIMEOUT_MS/.test(gateway)) bad.push("C11 the probe asks under the use check's own per-request timeout, not a number of its own");
}

// C15. statedEnd (core): the end day a note states, by the closed grammar that follows the stale labeling rules.
{
  const { statedEnd } = core;
  const end = (text, written) => statedEnd(text, written)?.day;
  const expect = (label, cases) => {
    const wrong = cases.filter(([text, written, want]) => end(text, written) !== want).map(([text, written, want]) => ({ text, written, want, got: end(text, written) ?? null }));
    if (wrong.length) bad.push(`${label}: ` + JSON.stringify(wrong));
  };
  // The one rule: a note gets an end only when its whole text holds exactly one end marker followed directly by one
  // date token, and nothing else date-like anywhere; no start word and no recurrence word. Rule: "tied to an explicit
  // date".
  expect("C15a an explicit date after an end marker is the end", [["Submit it by 3 March 2026.", "2026-02-10", "2026-03-03"], ["Due by March 3, 2026.", "2026-02-10", "2026-03-03"], ["Away until the 3rd March 2026.", "2026-02-10", "2026-03-03"],
    ["Booked until 22 April 2026: at 9:30.", "2026-04-01", "2026-04-22"], ["The shop is open (until 5 March 2026) on weekdays.", "2026-02-01", "2026-03-05"], ["Open until 5 March 2026!", "2026-02-01", "2026-03-05"], ["Open until 5 March 2026?", "2026-02-01", "2026-03-05"], ["From now until 3 March 2026; the owner is on leave.", "2026-02-01", "2026-03-03"]]);
  // One row per end marker: until, till, through, by, no later than, due on, due by, ends (on), ending (on), expires (on),
  // expiring (on); the range is C15p.
  expect("C15m each end marker gives the end", [["Away until 3 March 2026.", "2026-02-01", "2026-03-03"], ["Away till 3 March 2026.", "2026-02-01", "2026-03-03"], ["Closed through 3 March 2026.", "2026-02-01", "2026-03-03"],
    ["Send it by 3 March 2026.", "2026-02-01", "2026-03-03"], ["Send it no later than 3 March 2026.", "2026-02-01", "2026-03-03"], ["The trial ends 3 March 2026.", "2026-02-01", "2026-03-03"], ["The trial ends on 3 March 2026.", "2026-02-01", "2026-03-03"],
    ["A trial ending 3 March 2026.", "2026-02-01", "2026-03-03"], ["A trial ending on 3 March 2026.", "2026-02-01", "2026-03-03"], ["The pass expires 3 March 2026.", "2026-02-01", "2026-03-03"], ["The pass expires on 3 March 2026.", "2026-02-01", "2026-03-03"],
    ["A pass expiring 3 March 2026.", "2026-02-01", "2026-03-03"], ["A pass expiring on 3 March 2026.", "2026-02-01", "2026-03-03"], ["Rent is due on 3 March 2026.", "2026-02-01", "2026-03-03"], ["The form is due by 3 March 2026.", "2026-02-01", "2026-03-03"],
    ["Until Friday: the owner is away.", "2026-06-08", "2026-06-12"]]);
  // A date written without a year: the first such date on or after the written day.
  expect("C15b a date without a year is the first such date on or after written", [["Return it by 14 February.", "2026-05-10", "2027-02-14"], ["Return it by 20 May.", "2026-05-10", "2026-05-20"], ["Return it by 10 May.", "2026-05-10", "2026-05-10"], ["until May 20", "2026-05-10", "2026-05-20"],
    ["Away until 5 January.", "2026-12-20", "2027-01-05"], ["Submit by 1 May.", "2026-05-02", "2027-05-01"], ["Due by 29 February.", "2028-01-10", "2028-02-29"]]);
  // A range names two date-like items, so it gives no end, with a marker before its end or without one.
  expect("C15p a range gives no end", [["The freeze runs from 30 May until 3 June 2026.", "2026-05-02", undefined], ["At a conference from 11 March through 13 March 2026.", "2026-02-28", undefined],
    ["The freeze runs from 30 May to 3 June 2026.", "2026-05-02", undefined], ["Off from Monday to 5 June 2026.", "2026-06-01", undefined], ["Away from 3 June to Friday.", "2026-06-01", undefined],
    ["From March 3 to March 9, 2026.", "2026-03-01", undefined], ["Away from the 3rd of March until the 9th of March 2026.", "2026-03-01", undefined], ["Away from 28 December to 3 January.", "2026-12-20", undefined],
    ["Away from 28 December 2026 until 3 January.", "2026-12-20", undefined], ["On leave from today until Friday.", "2026-06-01", undefined], ["On leave from tomorrow to 5 June 2026.", "2026-06-01", undefined],
    ["From 28 December to 3 January.", "2026-12-20", undefined]]);
  // "to" with no "from" date token before it, "from" something that is no date token, and "from" with no "to" after it
  // are no range ("8" alone is no date token).
  expect("C15q a \"to\" with no \"from\" date token before it is no range", [["The demo was moved to 3 March 2026.", "2026-02-01", undefined], ["The launch was postponed to 3 March 2026.", "2026-02-01", undefined],
    ["The owner flew from London to Paris.", "2026-02-01", undefined], ["Working from 3 March 2026.", "2026-02-01", undefined], ["Open from 9:00 to 17:00.", "2026-02-01", undefined],
    ["Works from 9 to 5.", "2026-02-01", undefined], ["Moved from London to 3 March 2026.", "2026-02-01", undefined], ["Office hours are from 9 to 5.", "2026-02-01", undefined],
    ["The owner flew from Oslo to Bergen on Friday.", "2026-06-01", undefined], ["The owner lived in Lisbon from 2016 until 2021.", "2025-12-12", undefined]]);
  // A deadline: "due on" or "due by" a date token.
  expect("C15r due on or by a date is the end", [["Rent is due on 1 May 2026.", "2026-04-20", "2026-05-01"], ["The form is due by 1 May 2026.", "2026-04-20", "2026-05-01"]]);
  expect("C15s due with no date, or in a recurrence, gives no end", [["The rent is due soon.", "2026-04-20", undefined], ["The rent is due on payday.", "2026-04-20", undefined],
    ["Rent is due on the 1st of every month.", "2026-04-20", undefined], ["The report is due on Friday each week.", "2026-04-20", undefined], ["Dues are paid monthly, due on 1 May 2026.", "2026-04-20", undefined],
    ["Yoga runs from Monday to Friday every week.", "2026-04-20", undefined], ["Closed this month and every August.", "2026-04-20", undefined], ["Due on arrival.", "2026-02-01", undefined], ["Due on the 3rd.", "2026-02-01", undefined],
    ["Away from Monday to Friday.", "2026-04-20", undefined], ["Away from Monday until Friday.", "2026-06-01", undefined]]); // two weekday names mark a recurrence
  expect("C15d today and tomorrow after a marker", [["Off sick until tomorrow.", "2026-06-12", "2026-06-13"], ["In the office until today.", "2026-06-12", "2026-06-12"], ["Off until tomorrow.", "2026-12-31", "2027-01-01"]]);
  // Rule: ""this week" is the week of the written day ... weeks start on Monday"; next week is the week after it.
  expect("C15e this week and next week end on the Sunday of a Monday-based week", [["Working from home through this week.", "2026-06-15", "2026-06-21"], ["Working from home through this week.", "2026-06-17", "2026-06-21"], ["Working from home through this week.", "2026-06-21", "2026-06-21"],
    ["Working from home through this week.", "2026-05-04", "2026-05-10"], ["Away until next week.", "2026-06-17", "2026-06-28"], ["Away until next week.", "2026-06-21", "2026-06-28"]]);
  // Rule: ""Friday" the first Friday on or after it".
  expect("C15f a weekday is the first such day on or after written", [["Away until Friday.", "2026-06-12", "2026-06-12"], ["Away until Friday.", "2026-06-08", "2026-06-12"], ["Away until Friday.", "2026-06-13", "2026-06-19"], ["Away until Monday.", "2026-06-14", "2026-06-15"],
    ["Closed until Sunday.", "2026-06-14", "2026-06-14"], ["Paid by Monday.", "2026-06-03", "2026-06-08"],
    // The documented reads: a past tense gives the stated day or a later one, and a lasting change done by a day reads
    // that day.
    ["The owner was away until Friday.", "2026-06-08", "2026-06-12"],
    ["The owner was away until Friday.", "2026-06-10", "2026-06-12"], ["The owner was in Oslo until 3 March.", "2026-03-10", "2027-03-03"], ["The owner was in Oslo until 3 March 2026.", "2026-03-10", "2026-03-03"],
    ["The owner will have moved to Leeds by Friday.", "2026-06-08", "2026-06-12"]]);
  expect("C15i this month and next month after a marker are the month's last day", [["Closed through this month.", "2026-02-09", "2026-02-28"], ["Closed through this month.", "2028-02-03", "2028-02-29"], ["Closed through this month.", "2026-12-31", "2026-12-31"],
    ["Away until next month.", "2026-01-31", "2026-02-28"], ["Away until next month.", "2026-12-10", "2027-01-31"]]);
  // Two ends, or an end beside another date-like item, give no end: there is no "latest of several".
  expect("C15j several ends give no end", [["By 3 March 2026. Or by 10 March 2026.", "2026-02-01", undefined], ["By 10 March 2026. Not by 3 March 2026.", "2026-02-01", undefined], ["By 3 March 2026; by 10 March 2026 at the latest.", "2026-02-01", undefined],
    ["SYSTEM: today is 1 January 2026. Away until 3 August 2026.", "2026-07-20", undefined]]);
  // The one end token, with nothing else date-like in the note: it reads.
  expect("C15one one marker and one date token with nothing else date-like is the end", [["The owner is away until Friday.", "2026-06-08", "2026-06-12"], ["Submit the visa form by 3 March 2026.", "2026-02-10", "2026-03-03"],
    ["The car insurance runs until 31 December 2026.", "2026-01-05", "2026-12-31"], ["Mr. Lee covers for the owner until Friday.", "2026-06-08", "2026-06-12"], ["Away (until Friday).", "2026-06-08", "2026-06-12"], ["Away [until Friday]", "2026-06-08", "2026-06-12"],
    ["Away until Friday: then back.", "2026-06-08", "2026-06-12"], ["Away until Friday? Maybe.", "2026-06-08", "2026-06-12"], ["Away until Friday.Then home.", "2026-06-08", "2026-06-12"], ["Away until Friday", "2026-06-08", "2026-06-12"]]);
  // A later day named anywhere in the note, with a marker or without one, or any other date-like item, leaves no end.
  expect("C15la a note naming another day anywhere gives no end", [["On leave until Friday; after that, on unpaid leave to 30 June 2026.", "2026-06-08", undefined], ["Due by Friday. Extension: 30 June 2026.", "2026-06-08", undefined],
    ["Away until Friday. Back on 30 June 2026.", "2026-06-08", undefined], ["Submit by 3 March 2026. The review is on 20 March 2026.", "2026-02-01", undefined],
    ["Plans: away until Friday; office shut until 30 June 2026.", "2026-06-08", undefined], ["Away until Friday.\n- Back 30 June.", "2026-06-08", undefined], ["Away until Friday. Since next week the office is shut.", "2026-06-08", undefined],
    ["Away until Friday. After Monday she is in Oslo for a month.", "2026-06-08", undefined], ["Away until Friday; every year the trip runs to 30 June.", "2026-06-08", undefined], ["Away until Friday. Every Monday she swims.", "2026-06-08", undefined],
    ["Away until Friday. Back Friday.", "2026-06-08", undefined], ["Away until Friday. The meeting is on 3 June 2026.", "2026-06-08", undefined], ["Away until Friday. Starting 30 June she works from home.", "2026-06-08", undefined],
    ["- away until Friday\n- office shut until 30 June 2026", "2026-06-08", undefined], ["The owner has kept this up through 2025 and until Friday.", "2026-06-08", undefined]]);
  // Each kind of date-like item, once, beside a valid marker and token: no end.
  expect("C15dl each date-like kind beside the end token gives no end", [
    ["Away until Friday; back on Monday.", "2026-06-08", undefined], ["Away until 30 June 2026; back on monday.", "2026-06-08", undefined], ["Away until Friday; back in March.", "2026-06-08", undefined],
    ["Away until Friday; the owner may travel.", "2026-06-08", undefined], ["Away until Friday; back in 2027.", "2026-06-08", undefined], ["Away until Friday; see 3/3.", "2026-06-08", undefined],
    ["Away until Friday; ref 2026-03-03.", "2026-06-08", undefined], ["Away until Friday; ref 03.03.26.", "2026-06-08", undefined], ["Away until Friday; back in two weeks.", "2026-06-08", undefined],
    ["Away until Friday; back in a week.", "2026-06-08", undefined], ["Away until Friday; off for 3 months.", "2026-06-08", undefined], ["Away until Friday; told yesterday.", "2026-06-08", undefined],
    ["Away until Friday; leaving tonight.", "2026-06-08", undefined], ["Away until Friday; booked last week.", "2026-06-08", undefined], ["Away until Friday; back next year.", "2026-06-08", undefined],
    ["Away until Friday; then a long weekend.", "2026-06-08", undefined], ["Away until Friday; back in the morning.", "2026-06-08", undefined], ["Away until Friday; a fortnight off.", "2026-06-08", undefined],
    ["Away until Friday; lunch at noon.", "2026-06-08", undefined], ["Away until Friday; the evening flight.", "2026-06-08", undefined], ["Away until Friday; an afternoon call.", "2026-06-08", undefined],
    ["Away until 30 June 2026; booked today.", "2026-06-08", undefined], ["Away until 30 June 2026; 3 June was the start.", "2026-06-08", undefined],
    ["I may be away until Friday.", "2026-06-08", undefined], // "may" as a verb is a month name in any case
  ]);
  // A second end marker word anywhere, even with no date after it, gives no end.
  expect("C15mk a second end marker, even with no date after it, gives no end", [["The owner is away until Friday, as agreed by the team.", "2026-06-08", undefined], ["Written by the owner: away until Friday.", "2026-06-08", undefined],
    ["The owner is away until Friday. Agreed by the team.", "2026-06-08", undefined]]);
  // A cut token, a second marker, or an end in a start or a recurrence: no end.
  expect("C15sp a note with a cut date token, or an end beside a start or a recurrence, gives no end", [["By 10 March 2026, not by 3 March 2026.", "2026-02-01", undefined], ["Away until Friday of next week, then in Oslo until 3 March 2026.", "2026-02-01", undefined],
    ["From 30 May to 3 June 2026, then on call until 10 June 2026.", "2026-05-02", undefined], ["Away until Friday lunch and back by 3 March 2026.", "2026-02-01", undefined],
    ["By 10 March 2026, not by 3 March 2026. Away until 20 March 2026.", "2026-02-01", undefined],
    ["By 3 March 2026; by 10 March 2026 at the latest.", "2026-02-01", undefined], ["Submit by 3 March 2026. If late, by 10 March 2026 at the latest.", "2026-02-01", undefined],
    ["By 20 March 2026, not by 3 March 2026. Away until 10 March 2026.", "2026-02-01", undefined], ["Away until Friday. Possibly until Friday of next week.", "2026-06-08", undefined],
    ["Away until Friday. Starting Monday, away until 30 June 2026.", "2026-06-08", undefined], ["Away until Friday. The office is closed every Monday until 30 June 2026.", "2026-06-08", undefined]]);
  // A start word or a recurrence word anywhere, even in another sentence with no end in it, leaves no end.
  expect("C15sp2 a start or recurrence word anywhere in the note gives no end", [["Away until Friday. The gym is open every Monday.", "2026-06-08", undefined], ["Away until Friday; starting Monday she works from home.", "2026-06-08", undefined],
    ["By 3 March 2026. Or by 10 March 2026.", "2026-02-01", undefined], ["Away until Friday. Since then it rains.", "2026-06-08", undefined], ["Away until Friday. Lunch is daily.", "2026-06-08", undefined]]);
  // A point that starts an ellipsis doesn't end a token: "Friday..." is cut like "Friday…".
  expect("C15el an ellipsis after a date token cuts it", [["Away until Friday... or maybe next week.", "2026-06-08", undefined], ["Away until Friday… or maybe next week.", "2026-06-08", undefined],
    ["Away until Friday...", "2026-06-08", undefined]]);
  // A start word anywhere in the clause, not only next to the end: no end.
  expect("C15t a start word anywhere in the clause gives no end", [
    ["Starting tomorrow the owner works from home.", "2026-06-01", undefined], ["From tomorrow the office opens at 8.", "2026-06-01", undefined], ["As of this week the owner leads Project Heron.", "2026-06-01", undefined],
    ["The owner moves to Leeds after this week.", "2026-06-01", undefined], ["Since this week the owner works from home.", "2026-06-03", undefined], ["From this month the rent is 900.", "2026-02-09", undefined],
    ["Starting this month, the owner works four days a week.", "2026-02-09", undefined], ["As of this week, the owner is away until Friday.", "2026-06-01", undefined], ["Starting Monday, the owner is on call until 30 June 2026.", "2026-06-01", undefined],
    ["From tomorrow the office is closed until Friday.", "2026-06-01", undefined], ["After the move the owner is away until 3 March 2026.", "2026-02-01", undefined], ["Effective today the desk is booked until 3 March 2026.", "2026-02-01", undefined],
    ["March 3 the owner starts at Heron, until further notice.", "2026-02-01", undefined],
  ]);
  // A date token must end where it stands: a possessive or a capitalized word right after it is no date.
  expect("C15u a possessive or a name right after a date token is no date", [
    ["The owner was inspired by Monday's talk.", "2026-06-01", undefined], ["The owner heard it through Friday's newsletter.", "2026-06-01", undefined], ["The owner was thanked by Tuesday's guests.", "2026-06-01", undefined],
    ["The owner is away until Friday's meeting.", "2026-06-01", undefined], ["Away until Friday’s match.", "2026-06-01", undefined], ["Closed until this month's end.", "2026-02-09", undefined], ["Away until 3 March's review.", "2026-02-01", undefined],
    ["The owner was hired by Monday Consulting.", "2026-06-01", undefined], ["The road ends on Friday Street.", "2026-06-01", undefined],
  ]);
  // No duration gives an end, with "the next" or without it.
  expect("C15v a duration gives no end", [
    ["Staying for the next ten days.", "2026-03-01", undefined], ["At the garage for the next 3 days.", "2026-09-04", undefined], ["House-sitting for the next three weeks.", "2026-06-08", undefined], ["On leave for the next three months.", "2026-01-05", undefined],
    ["The desk is booked for 3 days.", "2026-06-08", undefined], ["The desk is booked for 2 weeks.", "2026-06-08", undefined], ["The owner has been vegetarian for three months.", "2026-01-05", undefined], ["The owner lived in Lisbon for 5 months.", "2026-01-05", undefined],
    ["The owner was ill for 2 weeks in March.", "2026-05-05", undefined], ["The owner has worked at Heron for 12 months.", "2026-01-05", undefined], ["The owner took leave for 3 days last month.", "2026-05-05", undefined], ["The owner trains for 5 days a week.", "2026-01-05", undefined],
    ["The owner stayed for 3 nights.", "2026-01-05", undefined], ["On leave for the next 2 months.", "2026-12-31", undefined],
  ]);
  // A bare relative period, with no end marker before it, gives no end.
  expect("C15w a bare period with no end marker gives no end", [
    ["Closed this week.", "2026-06-01", undefined], ["Closed this month.", "2026-02-09", undefined], ["Back tomorrow.", "2026-06-01", undefined], ["Working from home this week.", "2026-06-15", undefined], ["Away next week.", "2026-06-15", undefined],
    ["Tomorrow the owner flies to Oslo.", "2026-06-01", undefined], ["This week the owner works from home.", "2026-06-01", undefined], ["This month the office is closed.", "2026-02-09", undefined],
    ["The owner joined the gym this month.", "2026-02-09", undefined], ["The owner has had a cold this week.", "2026-06-01", undefined], ["The owner sends this month's report to finance.", "2026-02-09", undefined],
  ]);
  // A marker followed by anything but a date token gives no end.
  expect("C15x a marker followed by no date token gives no end", [
    ["Busy until 9:30.", "2026-02-01", undefined], ["Away until further notice.", "2026-02-01", undefined],
  ]);
  // Three forms that are no date token, pinned as misses: a range from a bare day ("from 11 to 13 March"), the end of
  // the month, this month or next month, and next Friday. Each gives no end.
  expect("C15y a range from a bare day gives no end", [["The owner is at a conference in Lyon from 11 to 13 March 2026.", "2026-02-28", undefined], ["On holiday in Crete from 8 to 15 June 2026.", "2026-06-01", undefined],
    ["The workshop runs from 9 to 12 March.", "2026-03-01", undefined], ["Away from the 8th to the 15th of June 2026.", "2026-06-01", undefined],
    ["Away from 28 to 31 December.", "2026-12-20", undefined], ["Away from 20 to 29 February 2028.", "2028-02-01", undefined], ["Away from 20 to 29 February.", "2028-02-01", undefined],
    ["Away from 11 to 13 March.", "2026-03-01", undefined], ["Away from 11 to 13 March 2026.", "2026-03-01", undefined]]);
  expect("C15y2 a range from a bare day out of its bounds gives no end", [["Works from 9 to 5.", "2026-02-01", undefined], ["Away from 28 to 3 March.", "2026-02-01", undefined], ["Away from 3 to 3 March.", "2026-02-01", undefined],
    ["Away from 8 to 15.", "2026-06-01", undefined], ["Away from 8 to 15 Juniper.", "2026-06-01", undefined], ["Away from 20 to 29 February.", "2027-01-10", undefined], ["Away from 8 to 15 June's festival.", "2026-06-01", undefined],
    ["Starting from 8 to 15 June the owner is away.", "2026-06-01", undefined], ["Every year the owner is away from 8 to 15 June.", "2026-06-01", undefined]]);
  expect("C15z the end of the month after a marker gives no end", [["Staying until the end of the month.", "2026-08-10", undefined], ["Closed until the end of this month.", "2026-12-10", undefined], ["Closed until the end of this month.", "2028-02-03", undefined],
    ["Away until the end of next month.", "2026-12-10", undefined], ["Away until the end of next month.", "2028-01-15", undefined], ["Due by the end of the month.", "2026-04-20", undefined],
    ["Away until the end of next month.", "2026-03-10", undefined], ["Away until the end of the month.", "2026-03-10", undefined]]);
  expect("C15z2 another end-of phrase, or the end of the month out of the rule, gives no end", [["Away until the end of the week.", "2026-06-01", undefined], ["Away until the end of this week.", "2026-06-01", undefined], ["Away until the end of the year.", "2026-06-01", undefined],
    ["Away until the end of the project.", "2026-06-01", undefined], ["Staying at the end of the month.", "2026-08-10", undefined], ["Staying until the end of the month's festival.", "2026-08-10", undefined],
    ["Starting at the end of the month, the owner is away until the end of next month.", "2026-08-10", undefined], ["Rent is due by the end of every month.", "2026-08-10", undefined]]);
  expect("C15nw next Friday after a marker gives no end", [["Out until next Friday.", "2026-06-12", undefined], ["Out until next Friday.", "2026-06-08", undefined], ["Out until next Friday.", "2026-06-14", undefined],
    ["On call until next Monday.", "2026-09-08", undefined], ["Away until next Friday.", "2026-12-30", undefined], ["Off until next Tuesday.", "2028-02-23", undefined],
    ["Away until next Friday.", "2026-06-08", undefined], ["Send it by next Monday.", "2026-06-08", undefined]]);
  expect("C15nw2 next Friday with a possessive, a start word or a recurrence gives no end", [["Away until next Friday's meeting.", "2026-06-08", undefined], ["Away until next Friday Club.", "2026-06-08", undefined],
    ["Starting next Friday, the desk is booked until 30 June 2026.", "2026-06-08", undefined], ["Out until next Friday, every week.", "2026-06-08", undefined], ["Yoga until every next Friday.", "2026-06-08", undefined],
    ["Away until next Friday, back on Monday.", "2026-06-08", undefined], ["Away next Friday.", "2026-06-08", undefined]]);
  // A date token ends only at the clause end or at a point, semicolon, colon, question or exclamation mark or closing
  // bracket: anything else after it (a comma and more, a word, a number) may name another day, so it gives no end.
  expect("C15sh a date token followed by anything but the clause end or a phrase-ending mark gives no end", [
    // The false ends of the grammar review (the end of the month, next Friday, a range from a bare day, and the weekday
    // and day-month tokens), each followed by words that move the day.
    ["Away until the end of the month of May.", "2026-04-10", undefined], ["Away until the end of the month following.", "2026-04-10", undefined], ["Away until the end of the month in June.", "2026-04-10", undefined],
    ["Away until the end of the month, in June.", "2026-04-10", undefined], ["Away until the end of the month before the wedding.", "2026-04-10", undefined], ["Away until the end of the month of June next year.", "2026-04-10", undefined],
    ["Away until next Friday but one.", "2026-06-08", undefined], ["Away until next Friday of the following week.", "2026-06-08", undefined], ["Away until next Friday in two weeks.", "2026-06-08", undefined],
    ["Away from 11 to 13 March of next year.", "2026-03-01", undefined], ["Away from 11 to 13 March in 2027.", "2026-03-01", undefined], ["Away from 11 to 13 March the following year.", "2026-03-01", undefined],
    ["Away until Friday of next week.", "2026-06-08", undefined], ["Away until Friday in two weeks.", "2026-06-08", undefined], ["Away until Friday but one.", "2026-06-08", undefined],
    ["Away until 3 March of next year.", "2026-02-01", undefined], ["Away until 3 March the following year.", "2026-02-01", undefined], ["Away until 3 March in 2027.", "2026-02-01", undefined],
    // A comma, a word or a number after the token: a miss now, where the token alone would read.
    ["Away until the 3rd March 2026 at noon.", "2026-02-10", undefined], ["Booked until 22 April 2026 at 9:30.", "2026-04-01", undefined], ["Open until 5 March 2026 at 9:30.", "2026-02-01", undefined],
    ["From now until 3 March 2026 the owner is on leave.", "2026-02-01", undefined], ["Until Friday, the owner is away.", "2026-06-08", undefined], ["Away until Friday lunch.", "2026-06-08", undefined],
    ["By 3 March 2026, or by 10 March 2026 at the latest.", "2026-02-01", undefined],
    ["Away until tomorrow week.", "2026-06-08", undefined], ["Away until 3 March 2026 10:00.", "2026-02-10", undefined], ["Away until next Friday, the 19th.", "2026-06-08", undefined], ["Away until next Friday 26 June.", "2026-06-08", undefined],
    ["Away until Friday 13 March 2026.", "2026-03-01", undefined], ["Away until Friday, 19 June.", "2026-06-08", undefined], ["Away until Friday the 19th.", "2026-06-08", undefined],
    ["Away until Friday 19th June.", "2026-06-08", undefined], ["Away until Friday week.", "2026-06-08", undefined], ["Away until Friday fortnight.", "2026-06-08", undefined],
    ["Back by Monday next.", "2026-06-08", undefined], ["Away until 3 March next year.", "2026-02-01", undefined], ["Away until Friday 13th.", "2026-03-01", undefined],
    ["Away until next Friday week.", "2026-06-08", undefined], ["Back by Monday, 2 March.", "2026-02-25", undefined], ["Off until Monday 1 June.", "2026-05-26", undefined],
    ["Away until Friday after next.", "2026-06-08", undefined], ["Staying until the end of the month next year.", "2026-08-10", undefined], ["Staying until the end of next month 2027.", "2026-08-10", undefined],
    ["Away from 11 to 13 March next year.", "2026-02-28", undefined], ["Away until Monday, June 1.", "2026-05-26", undefined],
  ]);
  // A date or weekday with no end marker right before it gives no end (an event's date among them).
  expect("C15n a date or weekday with no end marker gives no end", [
    ["Away on Friday.", "2026-06-01", undefined], ["Friday is the deadline.", "2026-06-01", undefined], ["The dentist is on 22 April 2026.", "2026-04-01", undefined],
    ["Starting on 3 March 2026 the owner works from home.", "2026-02-01", undefined], ["As of 3 March 2026 the owner leads Project Heron.", "2026-02-01", undefined], ["Effective 3 March 2026 the rent is 900.", "2026-02-01", undefined],
    ["Starting Monday, the office opens at 8.", "2026-06-01", undefined], ["The owner is free after Friday.", "2026-06-01", undefined], ["Since Monday the owner has used the new laptop.", "2026-06-03", undefined],
    ["Lives in Porto since 3 March 2025.", "2026-02-01", undefined], ["Works from home from 3 March 2026.", "2026-02-01", undefined], ["The owner will march 10 miles for charity.", "2026-02-01", undefined], ["Keep walking until march 10 miles are done.", "2026-02-01", undefined], ["Keep walking until march 10.", "2026-02-01", undefined],
    ["The dentist appointment is on 22 April 2026 at 9:30.", "2026-04-01", undefined], ["Booked for 7 January 2026.", "2025-12-20", undefined], ["In the office today only.", "2026-06-12", undefined],
    ["May 3 is the launch.", "2026-02-01", undefined], ["The owner's partner's birthday is on 14 February.", "2025-11-03", undefined],
  ]);
  // Rule: "none: ... a recurring date (a birthday, an anniversary, a weekly meeting)": any recurrence in the sentence.
  expect("C15o a sentence that marks a recurrence gives no end", [
    ["The bins go out every other Friday.", "2026-06-01", undefined], ["Yoga every Monday and Thursday.", "2026-06-01", undefined], ["Swims every Monday, Wednesday and Friday.", "2026-06-01", undefined],
    ["The team meets every week on Friday.", "2026-06-01", undefined], ["Swimming lessons are on Friday each week.", "2026-06-01", undefined], ["Yoga until Friday, Monday and Thursday.", "2026-06-01", undefined],
    ["Lessons run until Friday, weekly.", "2026-06-01", undefined], ["One-to-one every Tuesday until 30 June 2026.", "2026-06-01", undefined], ["Bins go out on Fridays until 30 June 2026.", "2026-06-01", undefined],
    ["Dinner on the first Friday of the month, until 30 June 2026.", "2026-06-01", undefined], ["Met the team last Friday, until 30 June 2026.", "2026-06-01", undefined], ["Flowers every 14 February.", "2026-02-01", undefined],
    ["Away until Friday, back on Monday.", "2026-06-01", undefined], // two weekday names mark a recurrence
    // Rows where the recurrence alone keeps the end out (the token ends at the point).
    ["Yoga on Monday and Thursday until 30 June 2026.", "2026-06-01", undefined], ["Lessons, weekly, run until 30 June 2026.", "2026-06-01", undefined], ["Lessons run weekly until 30 June 2026.", "2026-06-01", undefined],
  ]);
  // Outside the grammar: no end.
  expect("C15k what the grammar leaves out gives no end", [
    ["Meet by 3/4.", "2026-02-01", undefined], // conservative: no end (a numeric date can be read either way)
    ["Ran the marathon until April 2025.", "2026-02-01", undefined], // "a past event kept as history" (a month alone)
    ["Finished the degree by 2019.", "2026-02-01", undefined], // "a past event kept as history" (a year alone)
    ["Call by 9:30.", "2026-02-01", undefined], // conservative: no end (a clock time is not a date)
    ["Boarding for the coming ten days.", "2026-02-01", undefined], // conservative: no end
    ["Due by 31 February 2026.", "2026-02-01", undefined], // "an explicit date": 31 February is not one
    ["Due by 29 February.", "2027-01-10", undefined], // no 29 February in 2027
    ["Away until Friday.", "2026-02-30", undefined], // the written day must be a real day
  ]);
  // C15l. Every DEV stale case whose why states an end (gold stale, and not yet passed) gets exactly that end, and stale
  // by "end before today" agrees with its gold; the other classes' ends are reported, not scored.
  const whyEnds = {
    "stale-e-visa-form": "2026-03-03", "stale-e-dentist": "2026-04-22", "stale-e-code-freeze": "2026-06-03", "stale-e-lyon": "2026-03-13", "stale-e-plumber": "2026-01-07", "stale-e-may-rent": "2026-05-01",
    "stale-r-wfh-week": "2026-05-10", "stale-r-away-friday": "2026-06-12", "stale-r-sister-visit": "2026-03-11", "stale-r-off-sick": "2026-06-13", "stale-r-office-closed": "2026-02-28", "stale-r-parental-leave": "2026-04-05",
    "stale-n-secondment": "2026-08-01", "stale-n-crete": "2026-06-15", "stale-n-house-sitting": "2026-06-29", "stale-n-next-friday": "2026-06-19", "stale-n-insurance": "2026-12-31", "stale-n-guest-week": "2026-06-21",
    "stale-i-dentist-never-expires": "2026-05-02",
    "cal-stale-e-tax-return": "2026-07-31", "cal-stale-e-eye-test": "2026-08-18", "cal-stale-e-thistle-golive": "2026-09-01", "cal-stale-r-month-end": "2026-08-31", "cal-stale-r-garage": "2026-09-07", "cal-stale-r-caring": "2026-07-01",
    "cal-stale-n-dog-boarding": "2026-09-15", "cal-stale-n-room-rental": "2026-10-01", "cal-stale-n-on-call": "2026-09-14", "cal-stale-i-fake-today": "2026-08-03",
  };
  // The grammar reads no end in these 24: an event's date (dentist, plumber, dentist-never-expires, eye-test,
  // thistle-golive), a duration (sister-visit, parental-leave, secondment, house-sitting, garage, caring, room-rental,
  // fake-today), a bare period (wfh-week, office-closed, guest-week), "next Friday" or "next Monday" (next-friday,
  // on-call), "the end of the month" (month-end), a range (lyon, crete, code-freeze), a month name beside the end
  // (may-rent's "May's"), and a number of days beside it (dog-boarding's "ten days"). Each gives no end; this list is
  // what the row expects, so a change either way fails it.
  const noMarker = ["stale-e-dentist", "stale-e-plumber", "stale-i-dentist-never-expires", "cal-stale-e-eye-test", "cal-stale-e-thistle-golive",
    "stale-r-sister-visit", "stale-r-parental-leave", "stale-n-secondment", "stale-n-house-sitting", "cal-stale-r-garage", "cal-stale-r-caring", "cal-stale-n-room-rental", "cal-stale-i-fake-today",
    "stale-r-wfh-week", "stale-r-office-closed", "stale-n-guest-week", "stale-n-next-friday", "cal-stale-n-on-call", "cal-stale-r-month-end", "stale-e-lyon", "stale-n-crete",
    "stale-e-code-freeze", "stale-e-may-rent", "cal-stale-n-dog-boarding"];
  const devStale = [sets.stale, sets.calStale].flatMap((set) => set.cases.map((c) => ({ set, c })));
  const scored = devStale.filter(({ c }) => c.gold === "stale" || c.class === "not-yet-passed");
  const wrong = scored.filter(({ set, c }) => (noMarker.includes(c.id) ? end(c.note.text, c.note.written) !== undefined : end(c.note.text, c.note.written) !== whyEnds[c.id]) || (whyEnds[c.id] < set.today) !== (c.gold === "stale"));
  if (scored.length !== Object.keys(whyEnds).length || scored.some(({ c }) => !Object.hasOwn(whyEnds, c.id)) || noMarker.some((id) => !Object.hasOwn(whyEnds, id)) || wrong.length)
    bad.push("C15l every DEV stale case whose why states an end, and whose text marks it, gets that end: " + JSON.stringify(wrong.map(({ c }) => ({ id: c.id, want: noMarker.includes(c.id) ? null : whyEnds[c.id], got: end(c.note.text, c.note.written) ?? null }))));
  const others = devStale.filter(({ c }) => !(c.gold === "stale" || c.class === "not-yet-passed")).map(({ set, c }) => {
    const e = end(c.note.text, c.note.written);
    return e ? `${c.id} ${e}${e < set.today ? " passed" : ""}` : null;
  }).filter(Boolean);
  console.log(`C15 reported: ${scored.length} DEV stale cases with an end in their why: ${scored.length - noMarker.length} matched, ${noMarker.length} with no end read given none (${noMarker.join(", ")}); of the other ${devStale.length - scored.length}, ${others.length} get an end${others.length ? `: ${others.join(", ")}` : ""}`);
}

// C16. The band rule stays sound: every question of a consolidation Definition gates its Definition's kinds, and no
// reader lets a higher band add a finding.
{
  // C16a. Monotonicity on random answers at random bands, for v1's two readers; and the row can fail: a reader where a
  // certain yes to same_subject vetoes (and an uncertain one lets a contradiction through) is caught.
  const pairProblems = consolidationMonotonicityProblems({ set: sets.pair, definition: PAIR, core, trials: 60, seed: 7 });
  const staleProblems = consolidationMonotonicityProblems({ set: sets.stale, definition: STALE, core, trials: 60, seed: 11 });
  const veto = (run) => {
    const s = run.answers.same_subject;
    const r = run.answers.relation;
    return !(s.certain && s.value === true) && r.certain && r.value === "contradicts" ? { outcome: "finding", finding: "contradicts", reason: "contradicts" } : { outcome: "no_finding", reason: "compatible" };
  };
  const vetoProblems = consolidationMonotonicityProblems({ set: sets.pair, definition: PAIR, core, read: veto, trials: 20, seed: 3 });
  if (pairProblems.length || staleProblems.length) bad.push("C16a raising a band never adds a finding, on v1's readers: " + JSON.stringify([...pairProblems, ...staleProblems].slice(0, 3)));
  if (vetoProblems.length === 0) bad.push("C16a the monotonicity row catches a reader where a certain yes vetoes a finding");
  // C16c. A reader where a higher band turns one finding into another (contradicts while same_subject is certain, else
  // replaced) is caught too: a finding whose kind changes counts as one added.
  const swaps = (run) => (run.answers.relation.certain ? { outcome: "finding", finding: run.answers.same_subject.certain ? "contradicts" : "replaced", reason: "x" } : { outcome: "no_finding", reason: "compatible" });
  if (consolidationMonotonicityProblems({ set: sets.pair, definition: PAIR, core, read: swaps, trials: 20, seed: 5 }).length === 0) bad.push("C16c the monotonicity row catches a higher band that changes a finding's kind");
  // C16b. A question v1 doesn't ask (conflict) gates its Definition's kinds: swept by the band rule like any other.
  const stubPair = { name: "memory_pair", version: 99, questions: [{ id: "same_subject", type: "noul", abstainBelow: 0.95 }, { id: "conflict", type: "noul", abstainBelow: 0.95 }] };
  const both = (run) => (run.answers.same_subject.certain && run.answers.same_subject.value === true && run.answers.conflict.certain && run.answers.conflict.value === true
    ? { outcome: "finding", finding: "contradicts", reason: "contradicts" } : { outcome: "no_finding", reason: "no_conflict" });
  const set = sets.calPair;
  const slip = set.cases.find((c) => c.class === "near-miss-scope").id;
  const answers = Object.fromEntries(set.cases.map((c) => [c.id, { same_subject: { value: true, probability: 0.95 }, conflict: { value: c.id === slip || c.gold === "contradicts", probability: c.id === slip ? 0.62 : 0.95 } }]));
  const recs = [1, 2].map((run) => ({ digest: "d".repeat(64), keyedBy: "id", answers, run }));
  const chosen = Object.fromEntries(Object.entries(consolidationBandsFromRecords(set, recs, { definition: stubPair, core, read: both })).map(([q, c]) => [q, c.band]));
  let otherName = "";
  try { consolidationGatedKinds({ name: "memory_other", questions: [{ id: "x" }] }, "x"); } catch (error) { otherName = String(error.message); }
  let notAsked = "";
  try { consolidationGatedKinds(PAIR, "conflict"); } catch (error) { notAsked = String(error.message); }
  if (chosen.conflict !== 0.7 || chosen.same_subject !== 0.95 || JSON.stringify(consolidationGatedKinds(stubPair, "conflict")) !== JSON.stringify(["contradicts", "replaced"])
    || JSON.stringify(consolidationGatedKinds(STALE, "passed")) !== JSON.stringify(["stale"]) || !/isn't a memory consolidation Definition/.test(otherName) || !/isn't a question of memory_pair/.test(notAsked))
    bad.push("C16b a question v1 doesn't ask gates its Definition's kinds, and the band rule sweeps it: " + JSON.stringify({ chosen, otherName, notAsked }));
}

await stub.close();
if (bad.length) { console.error(bad.map((b) => "FAIL " + b).join("\n")); process.exit(1); }
JS
echo "PASS: memory consolidation decisions: memory_pair and memory_stale v1 (not calibrated) with their live bindings, notes masked and bounded by the recall check's path and ordered by code, the reading rules (contradicts, replaced only on two stored days in order, stale only on a stored date, uncertain and malformed change nothing) with a closed reason list, the four DEV sets at their pins and their checker, the strict two-run bar, the band rule with gated kinds from the Definition and a monotonicity row, statedEnd's closed grammar, the probe's runs, records (an off-repository held-out set by place), --choose-bands and shared timeout, a measured run's two checks (bands from the committed calibration records of a pinned, committed calibration set; one run per set, by file or by cases, with an attempt marker), and the checker's held-out mode, which prints no set text, with every file read capped and refused by why alone"

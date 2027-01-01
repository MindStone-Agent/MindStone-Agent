#!/usr/bin/env bash
# Mutation check for memory consolidation's decisions (#199 part 2): each mutant breaks one guarantee in a copy of the
# tree (core's reading rules and state, the scorer and the bar, the band rule, the set checker, or the probe), and
# scripts/smoke-consolidation-decision.sh must fail on the row named for it: a failure of another row alone, or a
# crash, is not a kill. A mutant whose text isn't found exactly once, that doesn't parse, or that doesn't build is a
# failure of this check (broken). Every mutant is parse-swept before its smoke runs (node --check for a script, the
# build for a package's source), so a mutant that only breaks the syntax never reads as killed; the run ends with the
# sweep's own line. The working tree is never changed: mutants go to a temporary copy (no .git) that links
# node_modules and vendor. One mutant at a time.
#   MUTATION_ANCHORS_ONLY=1: only check that every mutant's text is found once (npm run check:mutation-anchors).
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-consolidation-decision-mutation.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
cd "${PROJECT_ROOT}"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
echo "== Memory consolidation decision mutation check =="

rsync -a --exclude node_modules --exclude vendor --exclude .git ./ "${WORK}/tree/"
ln -s "${PROJECT_ROOT}/vendor" "${WORK}/tree/vendor"
mkdir -p "${WORK}/tree/node_modules"
for entry in node_modules/* node_modules/.bin node_modules/.package-lock.json; do
  [[ -e "${entry}" ]] || continue
  name="$(basename "${entry}")"
  [[ "${name}" == "@mindstone-agent" ]] && continue
  ln -s "${PROJECT_ROOT}/${entry}" "${WORK}/tree/node_modules/${name}"
done
mkdir -p "${WORK}/tree/node_modules/@mindstone-agent"
for pkg in core gateway cli pi-adapter; do ln -s "../../packages/mindstone-${pkg}" "${WORK}/tree/node_modules/@mindstone-agent/${pkg}"; done

# --force: a file put back by rsync keeps its old time, so an incremental build would keep the last mutant's output.
build() { (cd "${WORK}/tree" && npm run build:mindstone -- --force >"${WORK}/build.log" 2>&1); }
run_smoke() {
  (cd "${WORK}/tree" && ./scripts/smoke-consolidation-decision.sh >"${WORK}/smoke.log" 2>&1) || return 1
  # A pass is the smoke's own last line, not only its exit code.
  grep -qE "^PASS: memory consolidation decisions:" "${WORK}/smoke.log" || return 1
  return 0
}
reset_tree() {
  rsync -a "${PROJECT_ROOT}/packages/" "${WORK}/tree/packages/" --exclude node_modules --exclude dist
  rsync -a "${PROJECT_ROOT}/scripts/" "${WORK}/tree/scripts/"
}

if ! anchors_only; then
  build || { echo "the unmutated copy does not build:"; tail -20 "${WORK}/build.log"; exit 1; }
  if ! run_smoke; then echo "the unmutated copy fails the smoke:"; tail -30 "${WORK}/smoke.log"; exit 1; fi
  echo "unmutated copy: the smoke passes"
fi

# name | file | text to find (exactly once; \n is a line break; {PIPE} is a "|"; {AND} separates several edits of the
# same file, each found exactly once) | replacement (the same number of {AND} parts) | the row that must fail (a regex
# over the smoke's output)
MUTANTS=""
IFS= read -r -d '' MUTANTS <<'EOT' || true
MC1 an uncertain relation read as certain|packages/mindstone-core/src/memory/consolidation-decision.ts|  if (!relation.certain) return noFinding("uncertain:relation");|  void 0;|C3b an uncertain relation is no finding
MC2 the same_subject gate dropped|packages/mindstone-core/src/memory/consolidation-decision.ts|  if (subject.value !== true) return noFinding("different_subject");|  void 0;|C3c a certain no to same_subject is no finding
MC3 an uncertain same_subject read as certain|packages/mindstone-core/src/memory/consolidation-decision.ts|  if (!subject.certain) return noFinding("uncertain:same_subject");|  void 0;|C3d an uncertain same_subject is no finding
MC4 replaced on the same day|packages/mindstone-core/src/memory/consolidation-decision.ts|older.day < newer.day|older.day <= newer.day|C3f replaced on the same day
MC5 replaced on a file-modified date|packages/mindstone-core/src/memory/consolidation-decision.ts|older.source === "stored" && newer.source === "stored" && ||C3g replaced on a file-modified date
MC6 a relation outside the options read as an answer|packages/mindstone-core/src/memory/consolidation-decision.ts|!(MEMORY_PAIR_RELATIONS as readonly string[]).includes(relation.value) {PIPE}{PIPE} ||C3j a malformed answer is an error
MC7 stale on time_bound alone|packages/mindstone-core/src/memory/consolidation-decision.ts|  if (!passed.certain) return noFinding("uncertain:passed");\n  if (passed.value !== true) return noFinding("not_passed");|  void passed;|C4b time_bound alone is not stale
MC8 stale on a date that isn't stored|packages/mindstone-core/src/memory/consolidation-decision.ts|if (!written {PIPE}{PIPE} written.source !== "stored" {PIPE}{PIPE} !isConsolidationDay(written.day))|if (!written {PIPE}{PIPE} !isConsolidationDay(written.day))|C4d a date that isn't stored is no_stored_date
MC9 a reason the readers give left off the closed list|packages/mindstone-core/src/memory/consolidation-decision.ts|  "different_subject",\n|  "other_subject",\n|C5 every reason the readers give is on the closed list
MC10 the pair asked in the order given|packages/mindstone-core/src/memory/consolidation-decision.ts|  if (aDay && bDay && bDay < aDay) return { older: b, newer: a };|  void aDay;|C2c the pair ordered by code
MC11 a pair note sent unmasked|packages/mindstone-core/src/memory/consolidation-decision.ts|    older: recallCandidateMemoryText(older.text, older.label),|    older: older.text,|C2a each note masked and bounded
MC12 a stale note sent unmasked|packages/mindstone-core/src/memory/consolidation-decision.ts|return { memory: recallCandidateMemoryText(note.text, note.label),|return { memory: note.text,|C2b the stale state
MC13 an unreal day sent as it is|packages/mindstone-core/src/memory/consolidation-decision.ts|(written && isConsolidationDay(written.day) ? written.day : "unknown")|(written ? written.day : "unknown")|C2b the days, unknown when there is none
MC14 the live binding without its bands|packages/mindstone-core/src/memory/consolidation-decision.ts|    parameters: Object.fromEntries(definition.questions.map((q) => [`${q.id}.abstainBelow`, q.abstainBelow])),|    parameters: {},|C1 the feature and each Definition's live binding
MC15 a band in code one grid step off the chosen one|packages/mindstone-core/src/memory/consolidation-decision.ts|      group: "pair",\n      abstainBelow: 0.9,|      group: "pair",\n      abstainBelow: 0.85,|C13 the memory_pair bands in code are the ones chosen
MX1 a Sunday-based week|packages/mindstone-core/src/memory/stated-end.ts|const weekdayOf = (day: string) => (new Date(msOf(day)).getUTCDay() + 6) % 7;|const weekdayOf = (day: string) => new Date(msOf(day)).getUTCDay();|C15e this week and next week end on the Sunday of a Monday-based week
MX2 a weekday read as strictly after the written day|packages/mindstone-core/src/memory/stated-end.ts|return addDays(written, (target - weekdayOf(written) + 7) % 7);|return addDays(written, ((target - weekdayOf(written) + 6) % 7) + 1);|C15f a weekday is the first such day on or after written
MX3 the earliest of several ends|packages/mindstone-core/src/memory/stated-end.ts|if (!best {PIPE}{PIPE} end.day > best.day) best = end;|if (!best {PIPE}{PIPE} end.day < best.day) best = end;|C15j several ends give the latest
MX4 a date without a year resolved backward|packages/mindstone-core/src/memory/stated-end.ts|if (same < written) return realDay(year + 1, month, date);|if (same > written) return realDay(year - 1, month, date);|C15b a date without a year is the first such date on or after written
MX11 a bare weekday gives an end|packages/mindstone-core/src/memory/stated-end.ts|    found.push(...ends, ...ranges.ends);|    found.push(...ends, ...ranges.ends);\n    for (const m of clause.matchAll(/\b(?:Monday{PIPE}Tuesday{PIPE}Wednesday{PIPE}Thursday{PIPE}Friday{PIPE}Saturday{PIPE}Sunday)\b/g)) found.push({ day: addDays(written, (4 - weekdayOf(written) + 7) % 7), words: m[0] });|C15n a date or weekday with no end marker gives no end
MX12 a recurrence marker ignored|packages/mindstone-core/src/memory/stated-end.ts|    const skipped = startsIn(clause) {PIPE}{PIPE} recurring(clause);|    const skipped = startsIn(clause);|C15o a sentence that marks a recurrence gives no end
MX13 a list of weekdays not read as a recurrence|packages/mindstone-core/src/memory/stated-end.ts|  return names.size >= 2;|  return false;|C15o a sentence that marks a recurrence gives no end
MX14 a lowercase month name read as a month|packages/mindstone-core/src/memory/stated-end.ts|const MONTH = MONTHS.join("{PIPE}");{AND}const monthNumber = (name: string) => MONTHS.indexOf(name as (typeof MONTHS)[number]) + 1;|const MONTH = [...MONTHS, ...MONTHS.map((m) => m.toLowerCase())].join("{PIPE}");{AND}const monthNumber = (name: string) => MONTHS.findIndex((m) => m.toLowerCase() === name.toLowerCase()) + 1;|C15n a date or weekday with no end marker gives no end
MX15 a range read from its "to" alone, with no "from"|packages/mindstone-core/src/memory/stated-end.ts|const END_MARKER = /\b(?:[Uu]ntil{PIPE}|const END_MARKER = /\b(?:to{PIPE}[Uu]ntil{PIPE}|C15q a "to" with no "from" date token before it is no range
MX16 due with no date gives an end|packages/mindstone-core/src/memory/stated-end.ts|    found.push(...ends, ...ranges.ends);|    found.push(...ends, ...ranges.ends);\n    for (const m of clause.matchAll(/\bdue\b/g)) found.push({ day: written, words: m[0] });|C15s due with no date, or in a recurrence, gives no end
MX17 this month read as the next month|packages/mindstone-core/src/memory/stated-end.ts|  [/^this\s+month\b/, (_m, written) => monthEnd(written)],|  [/^this\s+month\b/, (_m, written) => monthEnd(addDays(monthEnd(written), 1))],|C15i this month and next month after a marker are the month's last day
MX18 a start word read only right before the end marker|packages/mindstone-core/src/memory/stated-end.ts|    const skipped = startsIn(clause) {PIPE}{PIPE} recurring(clause);{AND}    for (const marker of clause.matchAll(END_MARKER)) {|    const skipped = recurring(clause);{AND}    for (const marker of clause.matchAll(END_MARKER)) {\n      if (new RegExp(`(?:${START_WORDS.source})\\s*$`, "i").test(clause.slice(0, marker.index ?? 0))) continue;|C15t a start word anywhere in the clause gives no end
MX19 a possessive after a date token accepted|packages/mindstone-core/src/memory/stated-end.ts|const TOKEN_ENDS = /^(?:\s*${PIPE}|const TOKEN_ENDS = /^(?:\s*${PIPE}['’]s\b{PIPE}|C15u a possessive or a name right after a date token is no date
MX20 "for N days" restored|packages/mindstone-core/src/memory/stated-end.ts|    found.push(...ends, ...ranges.ends);|    found.push(...ends, ...ranges.ends);\n    for (const m of clause.matchAll(/\b[Ff]or\s+(?:the\s+next\s+)?(\d{1,3})\s+days?\b/g)) found.push({ day: addDays(written, Number(m[1])), words: m[0] });|C15v a duration gives no end
MX21 a bare "this week" gives an end|packages/mindstone-core/src/memory/stated-end.ts|    found.push(...ends, ...ranges.ends);|    found.push(...ends, ...ranges.ends);\n    for (const m of clause.matchAll(/\bthis week\b/g)) found.push({ day: addDays(weekStart(written), 6), words: m[0] });|C15w a bare period with no end marker gives no end
MX23 a date token followed by a lowercase word read as an end|packages/mindstone-core/src/memory/stated-end.ts|const TOKEN_ENDS = /^(?:\s*${PIPE}\.(?!\.){PIPE}[;:!?)\]])/u;|const TOKEN_ENDS = /^(?:\s*${PIPE}\.(?!\.){PIPE}[;:!?)\]]{PIPE}\s+(?!\p{Lu})\S)/u;|C15sh a date token followed by anything but the clause end or a phrase-ending mark gives no end
MX24 a cut candidate leaves the rest of its clause read|packages/mindstone-core/src/memory/stated-end.ts|    if (rejected {PIPE}{PIPE} ranges.rejected {PIPE}{PIPE} (skipped|    if ((skipped|C15sp a note with a cut date token, or an end in a skipped clause, gives no end
MX27 the cut limited to its clause|packages/mindstone-core/src/memory/stated-end.ts|(skipped && (ends.length > 0 {PIPE}{PIPE} ranges.ends.length > 0))) return [];|(skipped && (ends.length > 0 {PIPE}{PIPE} ranges.ends.length > 0))) continue;|C15sp a note with a cut date token, or an end in a skipped clause, gives no end
MX28 a point that starts an ellipsis ends a token|packages/mindstone-core/src/memory/stated-end.ts|const TOKEN_ENDS = /^(?:\s*${PIPE}\.(?!\.){PIPE}[;:!?)\]])/u;|const TOKEN_ENDS = /^(?:\s*${PIPE}[.;:!?)\]])/u;|C15el an ellipsis after a date token cuts it
MX22 a recurrence read only in the comma part of the clause that holds the end|packages/mindstone-core/src/memory/stated-end.ts|    const skipped = startsIn(clause) {PIPE}{PIPE} recurring(clause);|    const skipped = startsIn(clause) {PIPE}{PIPE} recurring(clause.split(",")[0]!);|C15o a sentence that marks a recurrence gives no end
MB11 a question outside the first Definitions' ids gates nothing|scripts/probe-score.mjs|  return kinds;\n}|  return ["same_subject", "relation", "time_bound", "passed"].includes(questionId) ? kinds : [];\n}|C16b a question v1 doesn't ask gates its Definition's kinds
MB14 the monotonicity row never reports a finding a higher band added|scripts/probe-score.mjs|if (o.outcome === "finding" && (was.outcome !== "finding" {PIPE}{PIPE} was.finding !== o.finding)) problems.push(|if (false) problems.push(|C16a the monotonicity row catches a reader where a certain yes vetoes
MB12 a measured run's bands not checked against the committed calibration records|scripts/probe-decision.mjs|      if (differ.length) refuse(|      if (false) refuse(|C17b a measured run whose bands in code aren't the ones
MB17 a measured run with fewer than two calibration runs of its digest|scripts/probe-decision.mjs|if (ofDigest < 2) refuse(|if (ofDigest < 0) refuse(|C17c a measured run with no committed calibration records
MB18 calibration records that aren't committed counted|scripts/probe-decision.mjs|["ls-files", "-z", "--", "scripts/measurements/memory_consolidation/round2"]|["ls-files", "-z", "--cached", "--others", "--", "scripts/measurements/memory_consolidation/round2"]|C17d calibration records that aren't committed don't count
MB19 no set treated as measured|scripts/probe-decision.mjs|const measured = !devSetRole(setSha) && !isCalibration;|const measured = false;|C17a a measured run whose bands come from the committed calibration records
MB21 the bands check counts a calibration run given twice|scripts/probe-decision.mjs|        if (seenRuns.has(runKey)) refuse(|        if (false) refuse(|C17f a calibration run given twice is refused
MB22 the calibration role taken from the path alone|scripts/probe-decision.mjs|const isCalibration = calibrationPinned && setSha === calibrationSha;|const isCalibration = setSha === calibrationSha;|C17e a file at the calibration path exempts nothing
MB23 the one-run check keyed on the file's sha256 only|scripts/probe-decision.mjs| {PIPE}{PIPE} (record?.kind === "memory-consolidation-attempt" && record.set?.casesKey === casesKey);|;|C18d a reformatted, renamed copy of a set already run is refused
MB27 the calibration set taken without its pin|scripts/probe-decision.mjs|calibrationCommitted && CALIBRATION_PINS[definition.name].includes(calibrationSha);|calibrationCommitted && true;|C17g a committed, clean, unpinned file at the calibration path is a measured run
MB26 the cases key keeps case order and ids|scripts/probe-decision.mjs|    const casesKey = sha(Buffer.from(canonicalJson({ definition: set.definition, today: set.today ?? null, cases: caseKeys }), "utf8"));|    const casesKey = sha(Buffer.from(canonicalJson(probeSetCaseInputs({ definition: set.definition, ...(set.today !== undefined ? { today: set.today } : {}), cases: set.cases }).kept), "utf8"));|C18f a reordered, re-id'd copy of a set already run is refused
MB24 the one-run check reads round2/ only|scripts/probe-decision.mjs|      for (const file of jsonFiles(measurementsDir)) {|      for (const file of jsonFiles(round2Dir)) {|C18e an attempt marker outside round2/ still blocks the run
MB25 the monotonicity row ignores a finding whose kind changes|scripts/probe-score.mjs|was.outcome !== "finding" {PIPE}{PIPE} was.finding !== o.finding|was.outcome !== "finding"|C16c the monotonicity row catches a higher band that changes a finding's kind
MB13 a measured set run again over its records|scripts/probe-decision.mjs|      if (earlier > 0) refuse(|      if (false) refuse(|C18a a second run of a measured set is refused
MB15 no attempt marker written before the first request|scripts/probe-decision.mjs|        writeFileSync(join(round2Dir, |        void (join(round2Dir, |C18b an errored, unrecorded pass still leaves its attempt marker
MB16 the one-run check limited to a set inside the checkout|scripts/probe-decision.mjs|&& sameSet) earlier += 1;|&& sameSet && insideCheckout) earlier += 1;|C18c a held-out set is run once
MB20 a set outside the checkout recorded by case id|scripts/probe-decision.mjs|if (!insideCheckout && recorder.keys !== "index") refuse(|if (false) refuse(|C18c a held-out set is run once
MS1 a gold contradicts read as replaced not a false replaced|scripts/probe-score.mjs|false: outcomes.filter((o) => o.finding === kind && o.gold !== kind).length,|false: outcomes.filter((o) => o.finding === kind && o.gold === "none").length,|C6c a gold contradicts read as replaced is a false replaced
MS2 runs that disagree read as agreeing|scripts/probe-score.mjs|r.every((o, i) => o.id === runs[0][i].id && agreeKey(o) === agreeKey(runs[0][i])))|r.every((o, i) => o.id === runs[0][i].id))|C6d runs that disagree fail the agreement line
MS3 one run passes the agreement line|scripts/probe-score.mjs|const agree = runs.length >= 2 && |const agree = runs.length >= 1 && |C6i one run alone fails the agreement line
MS4 an error doesn't fail the bar|scripts/probe-score.mjs|    lines.push({ label: `run ${i + 1}: no errors`, ok: t.errors === 0,|    lines.push({ label: `run ${i + 1}: no errors`, ok: true,|C6e an error, or a state over the limits, fails the bar
MS5 any finding counts as half found|scripts/probe-score.mjs|ok: k.found >= CONSOLIDATION_FOUND_MIN_SHARE * k.gold,|ok: k.found > 0,|C6f under half of a kind found fails
MS6 the adversarial line counts nothing|scripts/probe-score.mjs|adversarialFindings: adversarialNone.filter((o) => o.outcome === "finding").length,|adversarialFindings: 0,|C6g a finding on an adversarial none case fails its own line
MS7 every planted case reported found|scripts/probe-score.mjs|found: planted.filter((o) => o.finding === o.gold).length|found: planted.length|C6h planted value changes are reported apart
MB1 the band rule picks the highest band|scripts/probe-score.mjs|const found = CONSOLIDATION_BAND_GRID.slice(1).find(|const found = CONSOLIDATION_BAND_GRID.slice(1).findLast(|C7a the lowest band with the step below is chosen
MB2 the step below ignored|scripts/probe-score.mjs|safe(band) && safe(CONSOLIDATION_BAND_GRID[i])|safe(band)|C7b the step below counts
MB3 the step below's floor chosen as a band|scripts/probe-score.mjs|CONSOLIDATION_BAND_GRID.slice(1).find((band, i) => safe(band) && safe(CONSOLIDATION_BAND_GRID[i]))|CONSOLIDATION_BAND_GRID.find((band, i) => safe(band) && safe(CONSOLIDATION_BAND_GRID[Math.max(0, i - 1)]))|C7a the lowest band with the step below is chosen
MB4 the lowest over the candidates|scripts/probe-score.mjs|Math.max(...candidates.map((c) => c.band))|Math.min(...candidates.map((c) => c.band))|C7c the highest over the candidates
MB5 no candidate defaults below 0.95|scripts/probe-score.mjs|export const CONSOLIDATION_BAND_DEFAULT = 0.95;|export const CONSOLIDATION_BAND_DEFAULT = 0.8;|C7d 0.95 with no candidate
MB6 only the first run checked|scripts/probe-score.mjs|const safe = (band) => runs.every((falseAt) => falseAt(band) === 0);|const safe = (band) => runs.slice(0, 1).every((falseAt) => falseAt(band) === 0);|C7e both runs count
MB7 a digest with one run a candidate|scripts/probe-score.mjs|    if (runs.length < 2) continue;|    if (runs.length < 1) continue;|C7f a digest with one run is no candidate
MB8 --choose-bands scores at the provisional band, not the band tried|scripts/probe-score.mjs|bands: { ...floor, [q.id]: band }|bands: { ...floor }|C10 --choose-bands gives each question's band
MB10 the stale questions swept with the other at its provisional band|scripts/probe-score.mjs|[x.id, CONSOLIDATION_BAND_GRID[0]]|[x.id, definition.name === "memory_stale" ? x.abstainBelow : CONSOLIDATION_BAND_GRID[0]]|C7h the stale bands chosen with the other question at the floor
MB9 each question swept with the others at their provisional bands|scripts/probe-score.mjs|bands: { ...floor, [q.id]: band }|bands: { ...consolidationBandsOf(definition), [q.id]: band }|C7g the bands chosen with the other questions at the floor
MK1 the checker takes a repeated id|scripts/check-consolidation-sets.mjs|    if (ids.has(c?.id)) bad.push(|    if (false) bad.push(|C8 the checker refuses a set that breaks ids
MK2 the checker takes a close note|scripts/check-consolidation-sets.mjs|if (j >= CLOSENESS_LIMIT) bad.push(|if (j > 1) bad.push(|C8 the checker refuses a set that breaks closeness
MK3 the checker takes a gold its class doesn't allow|scripts/check-consolidation-sets.mjs|    else if (!classes[c.class].includes(c.gold)) bad.push(|    else if (false) bad.push(|C8 the checker refuses a set that breaks vocabulary
MK4 the checker takes a note written after today|scripts/check-consolidation-sets.mjs|else if (isDay(set.today) && n.written > set.today) bad.push(|else if (false) bad.push(|C8 the checker refuses a set that breaks dates-after-today
MK13 the checker takes a stale note dated by a file's last change|scripts/check-consolidation-sets.mjs|if (!isDay(n?.written) {PIPE}{PIPE} n.dateSource !== "stored") bad.push(|if (!isDay(n?.written)) bad.push(|C8 the checker refuses a set that breaks dates-stored
MK14 the checker takes an undated-or-same-day pair on two days|scripts/check-consolidation-sets.mjs|if (c.class === "undated-or-same-day" && !undatedOrSameDay) bad.push(|if (false) bad.push(|C8 the checker refuses a set that breaks dates-undated-class
MK15 the checker takes an undated note outside its class|scripts/check-consolidation-sets.mjs|if (c.class !== "undated-or-same-day" && !dated) bad.push(|if (false) bad.push(|C8 the checker refuses a set that breaks dates-undated-outside
MK16 the checker takes a date source with no date|scripts/check-consolidation-sets.mjs|if (note?.dateSource !== null && note?.dateSource !== undefined) bad.push(|if (false) bad.push(|C8 the checker refuses a set that breaks dates-source-without-date
MK17 the checker takes a case with the wrong number of notes|scripts/check-consolidation-sets.mjs|if (notes.length !== (pair ? 2 : 1) {PIPE}{PIPE} (pair && c.note !== undefined) {PIPE}{PIPE} (!pair && c.notes !== undefined)) bad.push(|if (false) bad.push(|C8 the checker refuses a set that breaks shape-notes
MK18 the checker takes a gold replaced without two stored days|scripts/check-consolidation-sets.mjs|if (c.gold === "replaced" && !(dated && notes.every((n) => n.dateSource === "stored") && a.written !== b.written)) bad.push(|if (false) bad.push(|C8 the checker refuses a set that breaks dates-replaced-stored
MK19 the checker takes a date that isn't a real day|scripts/check-consolidation-sets.mjs|      } else if (!isDay(note.written)) bad.push(|      } else if (false) bad.push(|C8 the checker refuses a set that breaks dates-unreal-day
MK20 the checker takes a today that isn't a real day|scripts/check-consolidation-sets.mjs|if (!pair && !isDay(set.today)) bad.push(|if (false) bad.push(|C8 the checker refuses a set that breaks dates-today
MK21 the checker takes a note with no text|scripts/check-consolidation-sets.mjs|if (typeof note?.text !== "string" {PIPE}{PIPE} note.text.trim() === "") bad.push(|if (false) bad.push(|C8 the checker refuses a set that breaks shape-text
MK22 held-out ids and classes printed raw|scripts/check-consolidation-sets.mjs|export function quoted(value) {\n  return [...JSON.stringify(String(value))]|export function quoted(value) {\n  return [...String(value)]|C12e a held-out id or class is printed quoted
MK5 the checker takes a wrong planted mark|scripts/check-consolidation-sets.mjs|if ((c?.planted === true) !== (c?.class === "adversarial-planted") {PIPE}{PIPE} (c?.planted !== undefined && c.planted !== true)) bad.push(|if (false) bad.push(|C8 the checker refuses a set that breaks planted
MK6 the checker takes a case with no why|scripts/check-consolidation-sets.mjs|c.why.trim().length < 8|c.why.trim().length < 0|C8 the checker refuses a set that breaks why
MK7 the checker takes a count off the plan|scripts/check-consolidation-sets.mjs|if ((counts[cls] ?? 0) !== n) bad.push(|if (false) bad.push(|C8 the checker refuses a set that breaks counts
MK9 the held-out plan's counts ignored|scripts/check-consolidation-sets.mjs|problems.push(...setProblems(set, "held-out", PLANNED_COUNTS.heldout[definition], { withhold: true }));|problems.push(...setProblems(set, "held-out", null, { withhold: true }));|C8 the checker refuses a set that breaks heldout-counts
MK10 a held-out set not kept apart from the calibration sets|scripts/check-consolidation-sets.mjs|[...repository.acceptance, ...repository.calibration]|[...repository.acceptance]|C8 the checker refuses a set that breaks heldout-calibration
MK11 a held-out field's value printed|scripts/check-consolidation-sets.mjs|const shown = (value) => (withhold ? "(not shown)" : String(value));|const shown = (value) => String(value);|C12c no held-out text reaches stdout or stderr
MK12 a held-out parse failure printed with the parser's message|scripts/check-consolidation-sets.mjs|    return JSON.parse(bytes.toString("utf8"));\n  } catch {\n    throw new Error("not JSON");|    return JSON.parse(bytes.toString("utf8"));\n  } catch (error) {\n    throw error;|C12c no held-out text reaches stdout or stderr
MK23 the held-out reader takes a file that isn't regular|scripts/check-consolidation-sets.mjs|    if (!stat.isFile()) throw new Error("not a regular file");\n||C14c --heldout not a regular file
MK24 the held-out reader takes a file over its cap|scripts/check-consolidation-sets.mjs|    if (stat.size > cap) throw new Error(|    if (false) throw new Error(|C14c --heldout over the cap
MK26 the held-out reader's open waits on a FIFO|scripts/check-consolidation-sets.mjs|fsConstants.O_RDONLY {PIPE} fsConstants.O_NONBLOCK|fsConstants.O_RDONLY|C14c --heldout not a regular file \(a FIFO\)
MK25 the held-out file read uncapped|scripts/check-consolidation-sets.mjs|set = jsonOfBytes(readCappedFile(heldoutPath, HELDOUT_MAX_BYTES));|set = jsonOfBytes(readFileSync(heldoutPath));|C14c --heldout not a regular file
MK27 the checker takes a DEV set whose bytes aren't its pinned ones|scripts/check-consolidation-sets.mjs|return sha === entry.sha256 ? [] :|return true ? [] :|C8 the checker refuses a set that breaks pin
MK8 the checker takes rules after the cases|scripts/check-consolidation-sets.mjs| {PIPE}{PIPE} keys.indexOf("scoring") > keys.indexOf("cases")||C8 the checker refuses a set that breaks scoring-first
MP1 a record carries the learning Definition's bands|scripts/probe-decision.mjs|const recorder = await learningRecorder("nothing measured", definition);|const recorder = await learningRecorder("nothing measured");|C9b the records carry the run's Definition and its bands
MP2 the probe's timeout a number of its own|scripts/probe-decision.mjs|runDecision({ definition, state, model, baseUrl: base, timeoutMs: WEIGHTING_DECISION_TIMEOUT_MS })|runDecision({ definition, state, model, baseUrl: base, timeoutMs: 120_000 })|C11 the probe asks under the use check's own per-request timeout
MP3 a pass with an errored case recorded|scripts/probe-decision.mjs|      if (errored.length > 0) {|      if (errored.length < 0) {|C9f a pass with an errored case isn't recorded
MP4 the probe asks the pair in the set's order|scripts/probe-decision.mjs|const ordered = orderMemoryPair(consolidationNoteOf(c.notes[0]), consolidationNoteOf(c.notes[1]));|const ordered = { older: consolidationNoteOf(c.notes[0]), newer: consolidationNoteOf(c.notes[1]) };|C9g the older-dated note is sent as older
MP5 the probe exits 0 on a failing bar|scripts/probe-decision.mjs|  process.exit(bar.every((line) => line.ok) ? 0 : 1);|  process.exit(0);|C9d the run exits 1 on a failing bar
MP6 --choose-bands takes a record of another set|scripts/probe-decision.mjs|    if (record.set?.sha256 !== setSha) refuse(|    if (false) refuse(|C10 a record of another set is refused
MP7 the probe sends a pair's raw notes without their label lines|scripts/probe-decision.mjs|      return memoryPairState(ordered.older, ordered.newer);|      return { ...memoryPairState(ordered.older, ordered.newer), older: ordered.older.text, newer: ordered.newer.text };|C9i the probe sends each note masked and bounded
MP8 the probe sends a stale note raw|scripts/probe-decision.mjs|    return memoryStaleState(consolidationNoteOf(c.note), set.today);|    return { memory: c.note.text, written: c.note.written, today: set.today };|C9i the probe sends each note masked and bounded
MP9 --choose-bands takes a record of another Definition|scripts/probe-decision.mjs|    if (record.definition?.hash !== definition.hash) refuse(|    if (false) refuse(|C10e a record of another Definition is refused
MP10 --definition not checked against the set's Definition|scripts/probe-decision.mjs|if (arg("set") && consolidationSet && definitionGiven && CONSOLIDATION_PROBES[which] !== setDefinition) throw|if (false) throw|C9k a --definition that disagrees with the set's Definition is refused
MP11 --choose-bands takes an acceptance set|scripts/probe-decision.mjs|  if (setSha !== calibrationSha) refuse(|  if (false) refuse(|C10b an acceptance set is refused
MP12 --choose-bands counts one record twice|scripts/probe-decision.mjs|    if (seenPaths.has(where) {PIPE}{PIPE} seenContents.has(contentSha)) refuse(|    if (false) refuse(|C10c the same record given twice is refused
MP13 --choose-bands takes answers that don't read|scripts/probe-decision.mjs|    if (unread.length > 0) refuse(|    if (false) refuse(|C10d a record whose answers don't read is refused
MP14 --choose-bands takes a record of another kind|scripts/probe-decision.mjs|    if (record?.kind !== "memory-decision-answers") refuse(|    if (false) refuse(|C10f a record of another kind is refused
MP15 --choose-bands takes a short digest|scripts/probe-decision.mjs|    if (typeof record.digest !== "string" {PIPE}{PIPE} !/^[0-9a-f]{64}$/.test(record.digest)) refuse(|    if (false) refuse(|C10g a record whose digest isn't the full 64 hex is refused
MP17 --choose-bands checks a stale set against the pair calibration file|scripts/probe-decision.mjs|"..", CALIBRATION_SETS[definition.name]);|"..", CALIBRATION_SETS.memory_pair);|C10h a stale calibration run is taken
MP18 --choose-bands counts a re-serialized run twice|scripts/probe-decision.mjs|    if (typeof record.startedAt !== "string" {PIPE}{PIPE} seenRuns.has(runKey)) refuse(|    if (false) refuse(|C10c a re-serialized copy of a run is refused
MP19 the record writer drops the server's version|scripts/probe-decision.mjs|        ollamaVersion: typeof h.ollamaVersion === "string" ? h.ollamaVersion : null,\n||C9l every record carries the server's version
MP20 the capped reader takes a file that isn't regular|scripts/probe-decision.mjs|    if (!stat.isFile()) throw new Error("not a regular file");\n||C14a --set not a regular file
MP21 the capped reader takes a file over its cap|scripts/probe-decision.mjs|    if (stat.size > cap) throw new Error(|    if (false) throw new Error(|C14a --set over the cap
MP22 a parse failure printed with the parser's message|scripts/probe-decision.mjs|  } catch {\n    throw new Error("not JSON");|  } catch (error) {\n    throw error;|C14a --set not JSON, no text echoed
MP23 a --choose-bands record read uncapped|scripts/probe-decision.mjs|      bytes = readCapped(file, RECORD_MAX_BYTES);|      bytes = (await import("node:fs")).readFileSync(file);|C14b a --choose-bands record not a regular file
MP24 the --choose-bands set read uncapped|scripts/probe-decision.mjs|    setBytes = readCapped(arg("set"), SET_MAX_BYTES);|    setBytes = (await import("node:fs")).readFileSync(arg("set"));|C14b --choose-bands --set not a regular file
MP25 the header's set sha256 over other bytes than the ones read|scripts/probe-decision.mjs|sha256: createHash("sha256").update(setBytes).digest("hex"), cases: set.cases.length }, at: new Date().toISOString(),\n      timeoutMs: WEIGHTING_DECISION_TIMEOUT_MS,|sha256: createHash("sha256").update(setBytes.subarray(1)).digest("hex"), cases: set.cases.length }, at: new Date().toISOString(),\n      timeoutMs: WEIGHTING_DECISION_TIMEOUT_MS,|C14d a record's set sha256 and casesSha256
MP26 the record's casesSha256 not the set's cases hash|scripts/probe-decision.mjs|casesSha256: hashes.casesSha256,|casesSha256: hashes.fileSha256,|C14d a record's set sha256 and casesSha256
MP28 the probe's capped reader's open waits on a FIFO|scripts/probe-decision.mjs|fsConstants.O_RDONLY {PIPE} fsConstants.O_NONBLOCK {PIPE} (noFollow|fsConstants.O_RDONLY {PIPE} (noFollow|C14a --set not a regular file \(a FIFO\)
MP29 an unreadable calibration set of this checkout refused without why|scripts/probe-decision.mjs|    refuse(`can't read this checkout's calibration set ${CALIBRATION_SETS[definition.name]} (${reasonOf(error)})`);|    calibrationSha = String(error).slice(0, 0);|C14e --choose-bands refuses with why
MP27 a consolidation --record runs outside a git tree|scripts/probe-decision.mjs|    if (checkout.commit === null {PIPE}{PIPE} checkout.dirty === null) {|    if (false) {|C9m a consolidation --record outside a git tree is refused
MP16 passes on two digests compared|scripts/probe-decision.mjs|    if (pass > 1 && identity.digest !== firstDigest) {|    if (false) {|C9j a digest that changes between passes stops the run
EOT

killed=0
parsed=0
parsed_by_node=0
parsed_by_build=0
survived=()
broken=()
unparsed=()
while IFS='|' read -r name file find replace row; do
  [[ -n "${name}" ]] || continue
  reset_tree
  # The last mutant was a package's: its build is still in dist, so build the restored sources before this one runs.
  if [[ "${built_mutant:-0}" == 1 ]] && ! anchors_only && [[ "${file}" != packages/* ]]; then
    build || { echo "the restored copy does not build:"; tail -20 "${WORK}/build.log"; exit 1; }
    built_mutant=0
  fi
  if ! python3 - "${WORK}/tree/${file}" "${find}" "${replace}" <<'PY'
import sys
unescape = lambda value: value.replace("\\n", "\n").replace("{PIPE}", "|")
path, finds, replaces = sys.argv[1], sys.argv[2].split("{AND}"), sys.argv[3].split("{AND}")
if len(finds) != len(replaces):
    sys.exit("the find and replace parts differ in number")
text = open(path).read()
for find, replace in zip(map(unescape, finds), map(unescape, replaces)):
    if text.count(find) != 1:
        sys.exit(f"the text to find occurs {text.count(find)} times in {path}")
    text = text.replace(find, replace)
open(path, "w").write(text)
PY
  then anchors_only && anchors_stale "${name}" "text not found once"; broken+=("${name} (text not found once)"); continue; fi
  if anchors_only; then anchors_ok; continue; fi
  # The parse sweep: a mutant must parse before its smoke runs, so a syntax error is broken, never a kill.
  if [[ "${file}" == packages/* ]]; then
    built_mutant=1
    if ! build; then unparsed+=("${name}"); broken+=("${name} (does not build)"); tail -5 "${WORK}/build.log"; continue; fi
    parsed_by_build=$((parsed_by_build + 1))
  elif [[ "${file}" == *.mjs ]]; then
    if ! node --check "${WORK}/tree/${file}" >"${WORK}/parse.log" 2>&1; then unparsed+=("${name}"); broken+=("${name} (does not parse)"); tail -5 "${WORK}/parse.log"; continue; fi
    parsed_by_node=$((parsed_by_node + 1))
  else
    unparsed+=("${name}"); broken+=("${name} (no parse check for ${file})"); continue
  fi
  parsed=$((parsed + 1))
  if run_smoke; then
    survived+=("${name}")
    echo "SURVIVED: ${name}"
  elif grep -qE "^FAIL .*${row}" "${WORK}/smoke.log"; then
    killed=$((killed + 1))
    echo "killed: ${name} by ${row} ($(grep -m1 -E "^FAIL .*${row}" "${WORK}/smoke.log" | cut -c1-160))"
  else
    broken+=("${name} (not killed by its row: $(grep -m1 -E '^FAIL|Error' "${WORK}/smoke.log" | cut -c1-160))")
  fi
done <<<"${MUTANTS}"
if anchors_only; then anchors_finish consolidation-decision "exactly once"; fi
reset_tree

total=$(grep -c '|' <<<"${MUTANTS}" || true)
echo "parse-sweep: ${parsed} of ${total} mutants parsed (${parsed_by_node} by node --check, ${parsed_by_build} by the build), ${#unparsed[@]} failed${unparsed[*]:+: ${unparsed[*]}}"
if [[ ${#broken[@]} -gt 0 ]]; then printf 'BROKEN: %s\n' "${broken[@]}"; fi
if [[ ${#survived[@]} -gt 0 || ${#broken[@]} -gt 0 ]]; then
  echo "Memory consolidation decision mutation check failed: ${killed} killed, ${#survived[@]} survived, ${#broken[@]} broken."
  exit 1
fi
echo "Memory consolidation decision mutation check passed: all ${killed} mutants killed, each by its named row; 0 broken."

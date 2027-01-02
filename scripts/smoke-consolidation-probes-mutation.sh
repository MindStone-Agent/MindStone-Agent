#!/usr/bin/env bash
# Mutation check for memory consolidation's cue probes and variant selection (#199 part 2): each mutant breaks one
# guarantee in a copy of the tree (the probe-file checker, --cue-probe and --cue-verdict, the controls, the proven-cue
# rule, the per-request timeout, or the selection), and scripts/smoke-consolidation-probes.sh must fail on the row named
# for it: a failure of another row alone, or a crash, is not a kill. A mutant whose text isn't found exactly once, or
# that doesn't parse, is a failure of this check (broken). Every mutant is parse-swept (node --check) before its smoke
# runs, so a mutant that only breaks the syntax never reads as killed; the run ends with the sweep's own line. The
# working tree is never changed: mutants go to a temporary copy (no .git) that links node_modules and vendor. One
# mutant at a time.
#   MUTATION_ANCHORS_ONLY=1: only check that every mutant's text is found once (npm run check:mutation-anchors).
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-consolidation-probes-mutation.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
cd "${PROJECT_ROOT}"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
echo "== Memory consolidation probes mutation check =="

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

build() { (cd "${WORK}/tree" && npm run build:mindstone -- --force >"${WORK}/build.log" 2>&1); }
run_smoke() {
  (cd "${WORK}/tree" && ./scripts/smoke-consolidation-probes.sh >"${WORK}/smoke.log" 2>&1) || return 1
  # A pass is the smoke's own last line, not only its exit code.
  grep -qE "^PASS: memory consolidation probes:" "${WORK}/smoke.log" || return 1
  return 0
}
reset_tree() {
  rsync -a "${PROJECT_ROOT}/scripts/" "${WORK}/tree/scripts/"
}

if ! anchors_only; then
  build || { echo "the unmutated copy does not build:"; tail -20 "${WORK}/build.log"; exit 1; }
  if ! run_smoke; then echo "the unmutated copy fails the smoke:"; tail -30 "${WORK}/smoke.log"; exit 1; fi
  echo "unmutated copy: the smoke passes"
fi

# name | file | text to find (exactly once; \n is a line break; {PIPE} is a "|") | replacement | the row that must fail
# (a regex over the smoke's output)
MUTANTS=""
IFS= read -r -d '' MUTANTS <<'EOT' || true
MP1 the checker takes a note-text edit that also changes another field|scripts/check-probe-files.mjs|if (touched.length === 1 && canon(touched[0].keys) === canon(["text"]) &&|if (touched.length === 1 && touched[0].keys.includes("text") &&|P1a the checker refuses a probe file that breaks note-text
MP2 the checker takes a base outside the DEV sets|scripts/check-probe-files.mjs|const entry = dev.get(ref?.set);|const entry = dev.get(ref?.set) ?? [...dev.values()][0];|P1a the checker refuses a probe file that breaks dev
MP17 a rename matched in the case given only|scripts/check-probe-files.mjs|const wordPattern = (word) => new RegExp(`(?<![\\p{L}\\p{N}])${word}(?![\\p{L}\\p{N}])`, "giu");|const wordPattern = (word) => new RegExp(`(?<![\\p{L}\\p{N}])${word}(?![\\p{L}\\p{N}])`, "gu");|P1a the checker refuses a probe file that breaks rename-case
MP18 a rename of a word the Definition says taken|scripts/check-probe-files.mjs|for (const r of renames) for (const word of [r.from, r.to]) if (typeof word === "string" && definitionSays(definition, word)) at(|for (const r of renames) for (const word of [r.from, r.to]) if (false) at(|P1a the checker refuses a probe file that breaks rename-definition-word
MP35 the cue-probe stale state carries more than core builds|scripts/probe-decision.mjs|    return memoryStaleState(consolidationNoteOf(asked.note), today);|    { const s0 = memoryStaleState(consolidationNoteOf(asked.note), today); return { ...s0, memory: "Ends 2026-03-03. " + s0.memory }; }|P4i a condition that adds a stated end is not asked
MP34 a variant in an unlisted slot scored|scripts/probe-score.mjs|if (!VARIANT_SLOTS[v.definition?.name]?.includes(v.slot)) throw|if (false) throw|P7f the stale slots are exactly S2
MP33 the stale S1 slot put back|scripts/probe-score.mjs|memory_stale: ["S2"] });|memory_stale: ["S1", "S2"] });|P7f the stale slots are exactly S2
MP32 a condition that adds a stated end asked again|scripts/probe-score.mjs|export const probeConditionAsked = (condition) => !(condition?.kind === "state-add" && condition?.key === "end");|export const probeConditionAsked = () => true;|P4i a condition that adds a stated end is not asked
MP30 a rename's new word left unchecked|scripts/check-probe-files.mjs|for (const word of [r.from, r.to])|for (const word of [r.from])|P1a the checker refuses a probe file that breaks rename-to-definition-word
MP31 a question's criteria left out of what it says|scripts/check-probe-files.mjs|"iu").test(questionWords(q)));|"iu").test(q.instructions));|P1a the checker refuses a probe file that breaks rename-criteria-word
MP3 a probe record holds the state asked|scripts/probe-decision.mjs|(record.items[item.id] ??= {})[condition] = entry;|(record.items[item.id] ??= {})[condition] = { ...entry, state: stateOf(item, condition) };|P2a --cue-probe's records and output hold no note text
MP4 a probe record keeps only the top option|scripts/probe-decision.mjs|for (const q of definition.questions) if (answers[q.id] !== undefined) tables[q.id] = probeAnswerTable(q, answers[q.id]);|for (const q of definition.questions) if (r.answers[q.id] !== undefined) tables[q.id] = { [String(r.answers[q.id].value)]: r.answers[q.id].probability };|P2b each answer's record holds the full option table
MP5 a replay that differs from the first measurement passes|scripts/probe-score.mjs|if (!want {PIPE}{PIPE} !sameProbeAnswers(got, want, PROBE_REPLAY_TOLERANCE)) {|if (false) {|P3a a replay that differs voids the family
MP6 stability read from the first pass only|scripts/probe-score.mjs|const [a, b] = passes.map((p) => p?.items?.[item.id]?.[condition]);|const [a, b] = [passes[0], passes[0]].map((p) => p?.items?.[item.id]?.[condition]);|P3b a case whose two passes differ is void
MP12 a half of the cases void before a family is inconclusive|scripts/probe-score.mjs|inconclusive: voidBase * 4 > baseItems.length|inconclusive: voidBase * 2 > baseItems.length|P3c over a quarter void is inconclusive
MP7 the placebo line dropped|scripts/probe-score.mjs|const hit = moved >= CUE_MOVE_MIN - CUE_EPS && placeboMove <= CUE_PLACEBO_MAX + CUE_EPS;|const hit = moved >= CUE_MOVE_MIN - CUE_EPS;|P4b the placebo's move of 0.05 is allowed
MP8 two thirds of the cases read as one half|scripts/probe-score.mjs|moved: hits * 3 >= 2 * n && hits >= CUE_MIN_CASES,|moved: hits * 2 >= n && hits >= CUE_MIN_CASES,|P4c two thirds of the cases must move
MP9 the 3-case minimum dropped|scripts/probe-score.mjs|moved: hits * 3 >= 2 * n && hits >= CUE_MIN_CASES,|moved: hits * 3 >= 2 * n,|P4d at least 3 cases must move
MP11 the flipped-readings line dropped|scripts/probe-score.mjs|flipped: readable && flips * 2 >= n,|flipped: readable,|P4e half the readings must flip
MP10 a move the other way allowed|scripts/probe-score.mjs|noReverse: reverse === 0,|noReverse: true,|P4f a move the other way of 0.05 is allowed
MT1p a probe Definition of two requests under one request's timeout|scripts/probe-decision.mjs|const timeoutOf = (definition) => decisionRequestGroups(definition).length * WEIGHTING_DECISION_TIMEOUT_MS;|const timeoutOf = (definition) => WEIGHTING_DECISION_TIMEOUT_MS;|P5 each probe request runs under the per-request timeout
MS1 the selection takes a record of any set|scripts/probe-score.mjs|if (!dev.get(r?.set?.sha256)) throw new Error(|if (false) throw new Error(|P7c a record of a set outside the DEV sets is refused
MS2 the selection ranks by found share before false findings|scripts/probe-score.mjs|      {PIPE}{PIPE} ((a.best?.falseFindings ?? Infinity) - (b.best?.falseFindings ?? Infinity))\n      {PIPE}{PIPE} ((b.best?.minFound ?? -1) - (a.best?.minFound ?? -1))|      {PIPE}{PIPE} ((b.best?.minFound ?? -1) - (a.best?.minFound ?? -1))\n      {PIPE}{PIPE} ((a.best?.falseFindings ?? Infinity) - (b.best?.falseFindings ?? Infinity))|P7a the selection follows its order
MS3 a variant selected with nothing DEV-eligible|scripts/probe-score.mjs|const top = ranking.find((s) => s.eligible);|const top = ranking[0];|P7b with nothing DEV-eligible, nothing is selected
MS4 the selection scores a digest with one run per DEV set|scripts/probe-score.mjs|if (cal.length < 2 {PIPE}{PIPE} acc.length < 2) {|if (cal.length < 1 {PIPE}{PIPE} acc.length < 1) {|P7e a digest with one run on a DEV set isn't scored
MP14 --cue-probe records on a dirty tree|scripts/probe-decision.mjs|if (checkout.dirty) stop(3,|if (false) stop(3,|P2d --cue-probe refuses a checkout with uncommitted changes
MP15 --cue-verdict takes passes of two digests|scripts/probe-decision.mjs|if (passes[0].digest !== passes[1].digest {PIPE}{PIPE} passes[0].pass === passes[1].pass) stop(2,|if (passes[0].pass === passes[1].pass) stop(2,|P6 --cue-verdict prints each condition's verdict
MP16 a diagnostic condition given a verdict|scripts/probe-score.mjs|const diagnostic = condition.diagnostic === true;|const diagnostic = false;|P4h a diagnostic condition gets no verdict
MP13 --cue-verdict takes a record of another probe file|scripts/probe-decision.mjs|if (passes.some((p) => p?.kind !== "memory-consolidation-probe" {PIPE}{PIPE} p.probe?.sha256 !== fileSha))|if (passes.some((p) => p?.kind !== "memory-consolidation-probe"))|P6 --cue-verdict prints each condition's verdict
EOT

killed=0
parsed=0
survived=()
broken=()
unparsed=()
while IFS='|' read -r name file find replace row; do
  [[ -n "${name}" ]] || continue
  reset_tree
  if ! python3 - "${WORK}/tree/${file}" "${find}" "${replace}" <<'PY'
import sys
unescape = lambda value: value.replace("\\n", "\n").replace("{PIPE}", "|")
path, find, replace = sys.argv[1], unescape(sys.argv[2]), unescape(sys.argv[3])
text = open(path).read()
if text.count(find) != 1:
    sys.exit(f"the text to find occurs {text.count(find)} times in {path}")
open(path, "w").write(text.replace(find, replace))
PY
  then anchors_only && anchors_stale "${name}" "text not found once"; broken+=("${name} (text not found once)"); continue; fi
  if anchors_only; then anchors_ok; continue; fi
  # The parse sweep: a mutant must parse before its smoke runs, so a syntax error is broken, never a kill.
  if [[ "${file}" == *.mjs ]]; then
    if ! node --check "${WORK}/tree/${file}" >"${WORK}/parse.log" 2>&1; then unparsed+=("${name}"); broken+=("${name} (does not parse)"); tail -5 "${WORK}/parse.log"; continue; fi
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
if anchors_only; then anchors_finish consolidation-probes "exactly once"; fi
reset_tree

total=$(grep -c '|' <<<"${MUTANTS}" || true)
echo "parse-sweep: ${parsed} of ${total} mutants parsed (node --check), ${#unparsed[@]} failed${unparsed[*]:+: ${unparsed[*]}}"
if [[ ${#broken[@]} -gt 0 ]]; then printf 'BROKEN: %s\n' "${broken[@]}"; fi
if [[ ${#survived[@]} -gt 0 || ${#broken[@]} -gt 0 ]]; then
  echo "Memory consolidation probes mutation check failed: ${killed} killed, ${#survived[@]} survived, ${#broken[@]} broken."
  exit 1
fi
echo "Memory consolidation probes mutation check passed: all ${killed} mutants killed, each by its named row; 0 broken."

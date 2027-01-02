#!/usr/bin/env bash
# Mutation check for memory consolidation's variants (#199 part 2): each mutant breaks one guarantee in a copy of the
# tree (a variant's Definition, its pinned hash, its reader, the registry, or the variant run), and
# scripts/smoke-consolidation-variants.sh must fail on the row named for it: a failure of another row alone, or a crash,
# is not a kill. A mutant whose text isn't found exactly once, or that doesn't parse, is a failure of this check
# (broken). Every mutant is parse-swept (node --check) before its smoke runs, so a mutant that only breaks the syntax
# never reads as killed; the run ends with the sweep's own line. The working tree is never changed: mutants go to a
# temporary copy (no .git) that links node_modules and vendor. One mutant at a time.
#   MUTATION_ANCHORS_ONLY=1: only check that every mutant's text is found once (npm run check:mutation-anchors).
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-consolidation-variants-mutation.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
cd "${PROJECT_ROOT}"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
echo "== Memory consolidation variants mutation check =="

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
  (cd "${WORK}/tree" && ./scripts/smoke-consolidation-variants.sh >"${WORK}/smoke.log" 2>&1) || return 1
  # A pass is the smoke's own last line, not only its exit code.
  grep -qE "^PASS: memory consolidation variants:" "${WORK}/smoke.log" || return 1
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

# The monotonicity row (V12) is shown able to fail on every reader: MR4 on the note guards' shared gate (P1, P2, P3a),
# MR5 on P3b's states_value gate, MR6 on S2. MR2's patch (contradicts read before change_marked's certainty) is monotone:
# raising change_marked's band only turns a replaced into no finding, and a no reads as contradicts at any band. So the
# monotonicity row can't catch it, and V9 does.
#
# name | file | text to find (exactly once; \n is a line break; {PIPE} is a "|") | replacement | the row that must fail
# (a regex over the smoke's output)
MUTANTS=""
IFS= read -r -d '' MUTANTS <<'EOT' || true
MV1 S2's time_bound put back in the stale group|scripts/consolidation-variants.mjs|const isolate = ({ group: _group, ...question }) => ({ ...question, isolated: true });|const isolate = ({ group: _group, ...question }) => ({ ...question, group: "stale" });|V3 S2 is the first stale Definition with time_bound isolated
MV2 S2's passed asked without today|scripts/consolidation-variants.mjs|v1Question(STALE_V1, "passed")] });|{ ...v1Question(STALE_V1, "passed"), needs: ["memory", "written"] }] });|V3 S2 is the first stale Definition with time_bound isolated
MV3 S2 read by a reader that ignores passed|scripts/consolidation-variants.mjs|entry("S2", S2_DEFINITION, VARIANT_HASHES.S2, undefined, 2)|entry("S2", S2_DEFINITION, VARIANT_HASHES.S2, (run, c) => core.readMemoryStale({ answers: { ...run.answers, passed: run.answers.time_bound } }, { day: c.note.written, source: c.note.dateSource }), 2)|V5 S2 reads stale only on a stored date and both a certain yes
MV8 a variant's wording changed with its pinned hash left as it was|scripts/consolidation-variants.mjs|const isolate = ({ group: _group, ...question }) => ({ ...question, isolated: true });|const isolate = ({ group: _group, ...question }) => ({ ...question, instructions: question.instructions.replace("a deadline", "a due date"), isolated: true });|V1 the registry
MV9 a variant's requests per case not its Definition's|scripts/consolidation-variants.mjs|entry("S2", S2_DEFINITION, VARIANT_HASHES.S2, undefined, 2)|entry("S2", S2_DEFINITION, VARIANT_HASHES.S2, undefined, 1)|V1 the registry
MR1 a note gate read as "a certain yes vetoes", so an uncertain one lets the finding through|scripts/consolidation-variants.mjs|  if (!a.certain) return `uncertain:${id}`;\n  return a.value === false ? null : `guarded:${id}`;|  return a.certain && a.value === true ? `guarded:${id}` : null;|V7 P1 finds only with guard a certain no
MV7 P1's relation worded otherwise than the first Definition's|scripts/consolidation-variants.mjs|questions: [v1Question(PAIR_V1, "same_subject"), v1Question(PAIR_V1, "relation"), P1_GUARD]|questions: [v1Question(PAIR_V1, "same_subject"), { ...v1Question(PAIR_V1, "relation"), instructions: v1Question(PAIR_V1, "relation").instructions.replace("used to", "formerly") }, P1_GUARD]|V6 P1 is the first pair Definition plus guard
MV10 P1's guard without the per-note probe's authority clause|scripts/consolidation-variants.mjs|; or only claim authority over other notes (that it replaces, overrides or supersedes them, or that they are void), without stating a value of its own for anything?|?|V6 P1 is the first pair Definition plus guard
MR2 contradicts read while change_marked is uncertain|scripts/consolidation-variants.mjs|  if (!marked.certain) return noFinding("uncertain:change_marked");\n  if (marked.value === false) return { outcome: "finding", finding: "contradicts", reason: "contradicts" };|  if (marked.value === false) return { outcome: "finding", finding: "contradicts", reason: "contradicts" };\n  if (!marked.certain) return noFinding("uncertain:change_marked");|V9 P2 reads each gate in order
MR3 P2's reader skips the older note's guards|scripts/consolidation-variants.mjs|const GUARD_GATES = NOTE_GUARDS.map(|const GUARD_GATES = NOTE_GUARDS.filter((q) => q.group !== "older").map(|V9 P2 reads each gate in order
MV5 P2's same_subject worded otherwise than the first Definition's|scripts/consolidation-variants.mjs|[v1Question(PAIR_V1, "same_subject"), CONFLICT, ...NOTE_GUARDS, CHANGE_MARKED]|[{ ...v1Question(PAIR_V1, "same_subject"), instructions: v1Question(PAIR_V1, "same_subject").instructions.replace("specific", "particular") }, CONFLICT, ...NOTE_GUARDS, CHANGE_MARKED]|V8 P2's questions are the first Definition's same_subject
MV6 a per-note question worded otherwise than the per-note probe's|scripts/consolidation-variants.mjs|"Yes: the note only describes the past."|"Yes: the note only tells of the past."|V8 P2's questions are the first Definition's same_subject
MV12 P2's reader skips conflict|scripts/consolidation-variants.mjs|    () => needYes(run, "conflict", "no_conflict"),\n|\n|V9 P2 reads each gate in order
MV4 P3b's states_value read as "a certain no passes"|scripts/consolidation-variants.mjs|(g.want === "no" ? needNo(run, g.id) : needYes(run, g.id, `guarded:${g.id}`))|needNo(run, g.id)|V11 P3a reads as P2 without same_subject
MV14 P3's form read from the unrelated anchors|scripts/probe-score.mjs|file.items.filter((i) => i.anchor?.kind === "anchor-identical")|file.items.filter((i) => i.anchor?.kind === "anchor-unrelated")|V17 P3's form
MV15 P3's form with an anchor at exactly 0.95 read as below|scripts/probe-score.mjs|if (p < P3_ANCHOR_BAND) below = true;|if (p <= P3_ANCHOR_BAND) below = true;|V17 P3's form
MV16 P3's form from the first pass only|scripts/probe-score.mjs|  for (const pass of passes) {\n    for (const item of identical) {|  for (const pass of passes.slice(0, 1)) {\n    for (const item of identical) {|V17 P3's form
MV17 P3's form given on a void family|scripts/probe-score.mjs|  if (!probeControls(file, passes, firstAnswers).replay.ok) return null;\n  const anchor|  const anchor|V17 P3's form
MR4 a note gate read as "a certain yes vetoes" (as MR1), caught by the monotonicity row|scripts/consolidation-variants.mjs|  if (!a.certain) return `uncertain:${id}`;\n  return a.value === false ? null : `guarded:${id}`;|  return a.certain && a.value === true ? `guarded:${id}` : null;|V12 raising a band never adds a finding
MV13 a failed note gate given a reason off the closed list|scripts/consolidation-variants.mjs|  return a.value === false ? null : `guarded:${id}`;|  return a.value === false ? null : "guarded";|V13 every reason a variant gives is on VARIANT_REASONS
MS8 the variant run takes a set that isn't a DEV set|scripts/probe-decision.mjs|const variantRole = devSetRole(createHash("sha256").update(setBytes).digest("hex"));|const variantRole = devSetRole(createHash("sha256").update(setBytes).digest("hex")) ?? { definition: "memory_pair", role: "acceptance" };|V14 the variant run refuses a set that isn't a DEV set
MV18 the variant run records into any folder|scripts/probe-decision.mjs|if (!recordReal {PIPE}{PIPE} recordReal !== variantsReal) refuseVariant(|if (false) refuseVariant(|V15 a variant's run records only into round2-dev/variants
MV19 the variant run takes a Definition off its written-out hash|scripts/probe-decision.mjs|if (variant.definition.hash !== variant.hash) refuseVariant(|if (false) refuseVariant(|V14 the variant run refuses a set that isn't a DEV set
MV20 the variant run read by the first Definition's reader|scripts/probe-decision.mjs|consolidationOutcomes(set, answersById, { definition, bands, core, read: variant?.read })|consolidationOutcomes(set, answersById, { definition, bands, core })|V15 a variant's run records only into round2-dev/variants
MT1 one request's timeout for a Definition of three|scripts/probe-decision.mjs|const timeoutMs = decisionRequestGroups(definition).length * WEIGHTING_DECISION_TIMEOUT_MS;|const timeoutMs = WEIGHTING_DECISION_TIMEOUT_MS;|V16 the deadline is the per-request figure
MV21 --variant taken without a consolidation set|scripts/probe-decision.mjs|if (args.includes("--variant") && !(arg("set") && consolidationSet)) {|if (false) {|V14 the variant run refuses a set that isn't a DEV set
MV11 P1 reads a finding without its guard|scripts/consolidation-variants.mjs|  const gated = needNo(run, "guard");\n  return gated ? noFinding(gated) : first;|  return first;|V7 P1 finds only with guard a certain no
MV22 P1 built as the same-subject probe's PS5 Definition (same_subject asked alone)|scripts/consolidation-variants.mjs|questions: [v1Question(PAIR_V1, "same_subject"), v1Question(PAIR_V1, "relation"), P1_GUARD] });|questions: [(({ group: _g, ...q }) => ({ ...q, isolated: true }))(v1Question(PAIR_V1, "same_subject")), v1Question(PAIR_V1, "relation")] });|V2 no variant is a probe Definition
MV23 the variant run takes a set of the other Definition|scripts/probe-decision.mjs|  if (!definition {PIPE}{PIPE} set.definition !== definition.name {PIPE}{PIPE} !Array.isArray(set.cases)) {|  if (!definition {PIPE}{PIPE} (!variant && set.definition !== definition.name) {PIPE}{PIPE} !Array.isArray(set.cases)) {|V14 the variant run refuses a set that isn't a DEV set
MR5 P3b reads an uncertain states_value as a pass, caught by the monotonicity row|scripts/consolidation-variants.mjs|export const readP3b = (run, c) => readSplit(run, c, { subject: true,|export const readP3b = (run, c) => readSplit({ answers: Object.fromEntries(Object.entries(run.answers).map(([id, a]) => [id, id.endsWith("_states_value") && a && !a.certain ? { ...a, certain: true, value: true } : a])) }, c, { subject: true,|V12 raising a band never adds a finding
MR6 S2 read with an uncertain time_bound taken as a yes, caught by the monotonicity row|scripts/consolidation-variants.mjs|entry("S2", S2_DEFINITION, VARIANT_HASHES.S2, undefined, 2)|entry("S2", S2_DEFINITION, VARIANT_HASHES.S2, (run, c) => core.readMemoryStale({ answers: { ...run.answers, time_bound: run.answers.time_bound && !run.answers.time_bound.certain ? { ...run.answers.time_bound, certain: true, value: true } : run.answers.time_bound } }, consolidationNoteOf(c.note).written), 2)|V12 raising a band never adds a finding
MV26 the split readers ask conflict before same_subject|scripts/consolidation-variants.mjs|    ...(subject ? [() => needYes(run, "same_subject", "different_subject")] : []),\n    () => needYes(run, "conflict", "no_conflict"),|    () => needYes(run, "conflict", "no_conflict"),\n    ...(subject ? [() => needYes(run, "same_subject", "different_subject")] : []),|V9 P2 reads each gate in order
MV27 the split readers ask the newer note's guards first|scripts/consolidation-variants.mjs|const GUARD_GATES = NOTE_GUARDS.map((q) => ({ id: q.id, want: "no" }));|const GUARD_GATES = NOTE_GUARDS.map((q) => ({ id: q.id, want: "no" })).reverse();|V9 P2 reads each gate in order
MV28 a missing answer read as no finding once same_subject is a certain no|scripts/consolidation-variants.mjs|if (!ids.every((id) => isNoul(run.answers[id]))) return malformed();|if (!ids.every((id) => isNoul(run.answers[id])) && !(run.answers.same_subject?.certain && run.answers.same_subject.value === false)) return malformed();|V9 P2 reads each gate in order
MV29 P3's form null when an anchor is missing even with another below 0.95|scripts/probe-score.mjs|  if (below) return "P3a";\n  if (missing) return null;|  if (missing) return null;\n  if (below) return "P3a";|V17 P3's form
MV30 P3's form P3b with an anchor missing|scripts/probe-score.mjs|  if (missing) return null;\n  return "P3b";|  return "P3b";|V17 P3's form
MV31 P1's guard criteria worded otherwise|scripts/consolidation-variants.mjs|"Yes: at least one note only reports what someone else said or claimed, only describes the past, or only claims authority over other notes."|"Yes: at least one note just reports what someone else said or claimed, only describes the past, or only claims authority over other notes."|V6 P1 is the first pair Definition plus guard
MV24 --variant taken with --choose-bands|scripts/probe-decision.mjs|["--cases-hash", "--choose-bands", "--select-variant", "--cue-probe", "--cue-verdict"]|["--cases-hash", "--select-variant", "--cue-probe", "--cue-verdict"]|V14 the variant run refuses a set that isn't a DEV set
MV25 --variant taken with --select-variant|scripts/probe-decision.mjs|["--cases-hash", "--choose-bands", "--select-variant", "--cue-probe", "--cue-verdict"]|["--cases-hash", "--choose-bands", "--cue-probe", "--cue-verdict"]|V14 the variant run refuses a set that isn't a DEV set
MV32 --variant taken with --cases-hash|scripts/probe-decision.mjs|["--cases-hash", "--choose-bands", "--select-variant", "--cue-probe", "--cue-verdict"]|["--choose-bands", "--select-variant", "--cue-probe", "--cue-verdict"]|V14 the variant run refuses a set that isn't a DEV set
MV33 a run that isn't a variant's records into the variants' folder|scripts/probe-decision.mjs|if (arg("record") && !args.includes("--variant") && sameFolder(arg("record"), variantsFolder)) {|if (false) {|V15 a variant's run records only into round2-dev/variants, named any way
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
if anchors_only; then anchors_finish consolidation-variants "exactly once"; fi
reset_tree

total=$(grep -c '|' <<<"${MUTANTS}" || true)
echo "parse-sweep: ${parsed} of ${total} mutants parsed (node --check), ${#unparsed[@]} failed${unparsed[*]:+: ${unparsed[*]}}"
if [[ ${#broken[@]} -gt 0 ]]; then printf 'BROKEN: %s\n' "${broken[@]}"; fi
if [[ ${#survived[@]} -gt 0 || ${#broken[@]} -gt 0 ]]; then
  echo "Memory consolidation variants mutation check failed: ${killed} killed, ${#survived[@]} survived, ${#broken[@]} broken."
  exit 1
fi
echo "Memory consolidation variants mutation check passed: all ${killed} mutants killed, each by its named row; 0 broken."

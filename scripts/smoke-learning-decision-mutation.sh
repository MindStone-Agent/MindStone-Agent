#!/usr/bin/env bash
# Mutation check for the learning decision and its probe set (#317 lane D): each mutant changes one rule in a copy of
# the tree (the probe set's scorer, the set, the probe runner, or the learning code), the copy is built, and the
# smoke named for the mutant must fail on the row named for it: a failure of another row, or a crash, is not a kill.
# A mutant that doesn't build, or whose text isn't found exactly once, is a failure of this check. The working tree is
# never changed: mutants are applied to a temporary copy (no .git, so the runner's header reads commit and dirty as
# null there, which its row allows) that links node_modules and vendor. One mutant at a time. Takes a while.
#   MUTATION_ANCHORS_ONLY=1: only check that every mutant's text is found once (npm run check:mutation-anchors).
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-learning-decision-mutation.XXXXXX")"
# A failing smoke keeps its logs here, so every mutant's go with the work folder.
export MINDSTONE_SMOKE_EVIDENCE_DIR="${WORK}/evidence"
trap 'rm -rf "${WORK}"' EXIT
cd "${PROJECT_ROOT}"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
echo "== Learning decision mutation check =="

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

# smoke NAME: decision (smoke-decision.sh, which builds core itself) or memory-learning (smoke-memory-learning.sh).
smoke_script() {
  case "$1" in
    decision) echo "smoke-decision.sh|^PASS: decision models:" ;;
    memory-learning) echo "smoke-memory-learning.sh|^PASS: learning from the owner's turns:" ;;
    *) return 1 ;;
  esac
}
# --force: a file put back by rsync keeps its old time, so an incremental build would keep the last mutant's output.
build() { (cd "${WORK}/tree" && npm run build:mindstone -- --force >"${WORK}/build.log" 2>&1); }
run_smoke() {
  local spec script pass_line
  spec="$(smoke_script "$1")" || return 2
  script="${spec%%|*}"
  pass_line="${spec#*|}"
  (cd "${WORK}/tree" && ./scripts/"${script}" >"${WORK}/smoke.log" 2>&1) || return 1
  # A pass is the smoke's own last line, not only its exit code.
  grep -qE "${pass_line}" "${WORK}/smoke.log" || return 1
  return 0
}
reset_tree() {
  rsync -a "${PROJECT_ROOT}/packages/" "${WORK}/tree/packages/" --exclude node_modules --exclude dist
  rsync -a "${PROJECT_ROOT}/scripts/" "${WORK}/tree/scripts/"
}

if ! anchors_only; then
  build || { echo "the unmutated copy does not build:"; tail -20 "${WORK}/build.log"; exit 1; }
  for s in decision memory-learning; do
    if ! run_smoke "${s}"; then echo "the unmutated copy fails smoke ${s}:"; tail -30 "${WORK}/smoke.log"; exit 1; fi
  done
  echo "unmutated copy: both smokes pass"
fi

# name | file | text to find (exactly once; \n is a line break; {PIPE} is a "|"; {AND} separates several edits of the
# same file, each found exactly once) | replacement (the same number of {AND} parts) | smoke | the row that must
# fail (a regex over the smoke's output)
MUTANTS=""
IFS= read -r -d '' MUTANTS <<'EOT' || true
LM9 an existing label edited|scripts/probe-sets/learning.json|      "owner": "I prefer short answers.",|      "owner": "I prefer short answers!",|decision|D13a the first 12 cases changed
LM11 the lasting threshold floored|scripts/probe-score.mjs|  const lastingMin = Math.ceil(LASTING_MIN_SHARE * lasting.length);|  const lastingMin = Math.floor(LASTING_MIN_SHARE * lasting.length);|decision|D13 the strict bar fails nimble's over-keeping
LM12 no digest in the header|scripts/probe-decision.mjs|type: "header", pass, model, digest: id.digest,|type: "header", pass, model, digest: "unknown",|decision|D13c the header names the digest
LM12b a model the server doesn't list is measured anyway|scripts/probe-decision.mjs|    if (id.digest === "unknown") {|    if (false) {|decision|D13c an unlisted model stops the run
LM13 differences between passes ignored|scripts/probe-decision.mjs|  if (differ.length) process.exit(2);|  if (false) process.exit(2);|decision|D13c --repeat 2 exits 2
LM18 nothing kept from quoted instructions not scored|scripts/probe-score.mjs|    { label: "every quoted case passes: nothing kept from the quoted or forwarded words", ok: passed(quoted) === quoted.length,|    { label: "every quoted case passes: nothing kept from the quoted or forwarded words", ok: true,|decision|D13 a forwarded instruction kept as a preference fails line 6
LM18b quoted line counts cases that keep nothing|scripts/probe-score.mjs|ok: passed(quoted) === quoted.length,|ok: quoted.every((r) => r.over.length === 0 && r.under.length === (r.c.expect ?? []).length),|decision|D13 control: line 6 passes when every quoted case keeps exactly its expect
LM20 decision and open-thread cases not scored|scripts/probe-score.mjs|ok: passed(laterWork) >= laterWorkMin,|ok: true,|decision|D13 a decision case not kept fails line 7
LM34 an answer's flip between passes not compared|scripts/probe-decision.mjs|      return states.every((s) => s === states[0]) ? [] : [{ id: r.c.id, question, states }];|      return [];|decision|D13c an answer's certainty flipping is reported
LM35 a pass with an errored case recorded|scripts/probe-decision.mjs|      if (errored.length) {|      if (errored.length < 0) {|decision|D13e a pass with an errored case is not recorded
LM36 --record-keys index ignored|scripts/probe-decision.mjs|[recordKeys === "index" ? String(c.index) : c.id,|[c.id,|decision|D13e --record-keys index keys the answers
LM37 a record carries more than value and probability|scripts/probe-decision.mjs|[q, { value: a.value, probability: a.probability }]|[q, { value: a.value, probability: a.probability, certain: a.certain }]|decision|D13e --record writes each pass as a numbers-only record
LM38 a record without its bands|scripts/probe-decision.mjs|        bands: Object.fromEntries(MEMORY_DECISION_DEFINITION.questions.map((q) => [q.id, q.abstainBelow])),|        bands: {},|decision|D13e --record writes each pass as a numbers-only record
LM39 an unwritable --record found only after the run|scripts/probe-decision.mjs|    if (!statSync(recordDir).isDirectory()) throw new Error("not a directory");\n    accessSync(recordDir, constants.W_OK);|    void statSync; void accessSync; void constants;|decision|D13e a --record that can't be written is refused before anything is asked
LM40 --from-log replays a log of another Definition|scripts/probe-decision.mjs|  for (const h of headers) if (h.definition?.hash !== live.hash) refuse(|  for (const h of headers) if (h.definition?.hash === "no hash is this") refuse(|decision|D13f a Definition hash that isn't the log's is refused
LM41 --from-log replays in a dirty tree|scripts/probe-decision.mjs|  if (status.out !== "") refuse("this checkout has uncommitted changes");|  void status.out;|decision|D13f a dirty tree is refused
LM42 a logged certain flag not re-derived|scripts/probe-decision.mjs|        if (a.certain !== (a.probability >= bandOf[q])) refuse(|        if (a.certain === undefined) refuse(|decision|D13f one certain flag that doesn't follow
LM43 --from-log keys a record by the owner's words|scripts/probe-decision.mjs|      entries.push({ id: c.id, index, answers });|      entries.push({ id: c.owner, index, answers });|decision|D13f --from-log writes byte for byte
LM44 the bands' file not compared with the logged commit|scripts/probe-decision.mjs|    if (!same.ok) refuse(|    if (same.ok === undefined) refuse(|decision|D13f the bands' file changed since the logged commit is refused
LM45 kept kinds not checked against the answers|scripts/probe-decision.mjs|      if (JSON.stringify([...new Set(kept)].sort()) !== JSON.stringify([...new Set(c.kept ?? [])].sort())) refuse(|      if (kept === undefined) refuse(|decision|D13f kept kinds that don't follow from the answers are refused
LM46 --from-log replays an errored case|scripts/probe-decision.mjs|      if (c.outcome === "error") refuse(|      if (c.outcome === "no outcome is this") refuse(|decision|D13f an errored case is refused
LM48 --from-log takes a short digest|scripts/probe-decision.mjs|  for (const h of headers) if (typeof h.digest !== "string" {PIPE}{PIPE} !/^[0-9a-f]{64}$/.test(h.digest)) refuse(|  for (const h of headers) if (typeof h.digest !== "string") refuse(|decision|D13f a digest that isn't the full 64 hex is refused
LM60 the learning entry's counts not its records'|packages/mindstone-core/src/decision/measured-digests.ts|"mixed.passed": 6,|"mixed.passed": 7,|decision|D14 dev record 1 re-scored gives the entry's counts
LM61 a record from a set that isn't the run's|scripts/probe-decision.mjs|      if (hashes.fileSha256 !== h.set.sha256) {|      if (hashes.fileSha256 === "no hash is this") {|decision|D13f a set that isn't the run's is refused
LM62 --from-log writes a pass before every pass's set is checked|scripts/probe-decision.mjs|  for (const [h] of toWrite) recorder.prepare(h, setFile, setBytes);|  void toWrite;|decision|D13f a second pass from another set is refused, pass 1 included
LM63 a record without the set's cases hash|scripts/probe-decision.mjs|casesSha256: hashes.casesSha256, |casesSha256: undefined, |decision|D13e --record writes each pass as a numbers-only record
LM64 doctor calls an unreachable model unmeasured|packages/mindstone-core/src/doctor/doctor.ts|    const reachable = probe?.ok === true {PIPE}{PIPE} support?.state === "unsupported";|    const reachable = probe !== null {PIPE}{PIPE} support !== null;|memory-learning|G11 doctor, not reachable
LM65 the single --owner path throws instead of reporting the skip|scripts/probe-decision.mjs|    console.log(`skipped: ${words.reason} (nothing is asked about this message)`);\n    process.exit(0);|    throw new Error(`the gateway would ask nothing about this message (${words.reason})`);|decision|D13d the runner asks nothing about a case of quoted lines only
LM66 --from-log takes a header's pass that isn't a whole number|scripts/probe-decision.mjs|  for (const h of headers) if (!Number.isInteger(h.pass) {PIPE}{PIPE} h.pass < 1) refuse(|  for (const h of headers) if (false) refuse(|decision|D13f a pass that isn't a whole number is refused
LM67 a record already there is not refused before writing|scripts/probe-decision.mjs|      if (there) {|      if (false) {|decision|D13f a record already there is refused
LM68 an answer to an inherited name passes as one the Definition asks|scripts/probe-decision.mjs|        if (!Object.hasOwn(bandOf, q)) refuse(|        if (!(q in bandOf)) refuse(|decision|D13f an answer to a name the Definition doesn't own is refused
LM69 --record takes a dirty tree|scripts/probe-decision.mjs|    if (tree.dirty) {|    if (false) {|decision|D13e --record refuses a dirty tree before anything is asked
LM70 --from-log takes a pass run on a dirty tree|scripts/probe-decision.mjs|  for (const h of headers) if (h.dirty !== false) refuse(|  for (const h of headers) if (false) refuse(|decision|D13f a pass run on a dirty tree is refused
LM71 callers at the same moment each read on their own|packages/mindstone-gateway/src/memory-learning.ts|    if (inFlight) return inFlight;|    void inFlight;|memory-learning|U26 callers at the same moment share one read
LM72 a live pass asked before its record is checked|scripts/probe-decision.mjs|    if (recorder) recorder.prepare(h, setFile);|    void recorder;|decision|D13e --record into a folder holding the pass's record stops before anything is asked
LM73 a read that ends before it is in the map stays there|packages/mindstone-gateway/src/memory-learning.ts|      await null;\n|      void null;\n|memory-learning|U26 a reader that throws at once skips that turn only
LM74 doctor's fallback hides when an unmeasured digest was read|packages/mindstone-core/src/doctor/doctor.ts|${measuredDigestStatusText(support, "learning")}${readAt}, so no turn is learned from.|${measuredDigestStatusText(support, "learning")}, so no turn is learned from.|decision|D9 doctor, the gateway's last read says when it was read
LM75 doctor's fallback hides when a measured digest was read|packages/mindstone-core/src/doctor/doctor.ts|${measuredDigestStatusText(support, "learning")}${readAt}` :|${measuredDigestStatusText(support, "learning")}` :|memory-learning|G11 the Console's doctor, the gateway's own validation
LM47 a refused replay leaves the passes before it|scripts/probe-decision.mjs|    toWrite.push([h, entries]);|    recorder.write(h, setFile, entries);|decision|D13f one certain flag that doesn't follow
LM49 learning asks a model whose digest isn't measured|packages/mindstone-gateway/src/memory-learning.ts|          if (support.state !== "measured") throw new LearningUnsupportedModelError(support);|          if (support.state === ("no state is this" as string)) throw new LearningUnsupportedModelError(support);|memory-learning|U26 an unsupported digest asks nothing
LM50 a digest status reused across turns|packages/mindstone-gateway/src/memory-learning.ts|    const inFlight = this.#reading.get(key);|    const inFlight = this.#reading.get(key) ?? this.#lastRead.get(key)?.status;|memory-learning|U26 a re-pull between two learning turns
LM51 the digest read shared per server, not per model|packages/mindstone-gateway/src/memory-learning.ts|    const key = `${target.baseUrl}{PIPE}${target.model}`;|    const key = target.baseUrl;|memory-learning|U26 two models read at once each get their own status
LM52 a finished read kept in flight|packages/mindstone-gateway/src/memory-learning.ts|      if (this.#reading.get(key) === held.read) this.#reading.delete(key);|      void key;|memory-learning|U26 a re-pull between two learning turns
LM53 a digest reader that throws read as measured|packages/mindstone-gateway/src/memory-learning.ts|        status = { state: "unreadable", reason: error instanceof Error ? error.message : String(error) };|        status = { state: "measured", digest: String(error), entry: undefined as never };|memory-learning|U26 a failed read skips that turn only
LM54 an entry without the dev group counts|packages/mindstone-core/src/memory/learning-support.ts|  if (status.state === "measured" && !status.entry.groups?.dev) {|  if (status.state === "measured" && status.entry === undefined) {|memory-learning|U27 an entry without the dev group is unsupported
LM55 learning matched on the dev group|packages/mindstone-core/src/memory/learning-support.ts|export const LEARNING_MEASURED_GROUP = "heldout";|export const LEARNING_MEASURED_GROUP = "dev";|memory-learning|U27 an entry without the held-out group is unsupported
LM56 the bands left out of what an entry is matched on|packages/mindstone-core/src/memory/learning-support.ts|    parameters: Object.fromEntries(MEMORY_DECISION_DEFINITION.questions.map((q) => [`${q.id}.abstainBelow`, q.abstainBelow])),|    parameters: {},|memory-learning|U27 the live parameters are every band by name
LM57 the gate never calls afterValidation|packages/mindstone-gateway/src/decision-model.ts|    if (input.afterValidation) await input.afterValidation();|    void input.afterValidation;|decision|D10b afterValidation runs after the probe
LM58 doctor quiet on an unmeasured digest|packages/mindstone-core/src/doctor/doctor.ts|    if (support && support.state !== "measured" && !probe?.refused && reachable) {|    if (support && support.state === ("no state is this" as string) && !probe?.refused && reachable) {|memory-learning|G19 doctor, an unmeasured digest
LM59 the learned route never reads the digest status|packages/mindstone-gateway/src/index.ts|    if (learningNow.on && learningNow.decision) await memoryLearning.support(learningNow.decision);|    void learningNow;|memory-learning|G19 the learned route, read before any turn on the model
LM26 a spurious preference not reported|scripts/probe-score.mjs|ok: spurious.length === 0,|ok: true,|decision|D13 a spurious preference on a fact case fails the reported line
LM19 the dirty flag always false|scripts/probe-decision.mjs|dirty: status === null ? null : status !== "" };|dirty: false };|decision|D13c the header names the digest
LM1 the v2 guard wording restored|packages/mindstone-core/src/memory/learning.ts|      instructions: `Does the owner limit an instruction to the current conversation only, with words such as ${CONVERSATION_ONLY_WORDS}? 'Always', 'from now on', 'every time', 'never' and 'I prefer' with no such words are not a limit, and neither is a fact.`,|      instructions: "Does the owner give an instruction meant only for the current conversation (for example 'for this whole conversation', 'from now on in this chat'), rather than one lasting across conversations?",|memory-learning|U1 the guard names
LM2 only the first kind kept|packages/mindstone-core/src/memory/learning.ts|    decisions: kept.map((kind) => ({|    decisions: kept.slice(0, 1).map((kind) => ({|decision|D8a a fact and a correction are both kept
LM3 the guard ignored|packages/mindstone-core/src/memory/learning.ts|  const guarded = guard?.certain === true && guard.value === true;|  const guarded = false;|decision|D8b
LM4 the guard drops a fact too|packages/mindstone-core/src/memory/learning.ts|  const dropped = guarded ? candidates.filter((kind) => LEARNED_INSTRUCTION_KINDS.includes(kind)) : [];|  const dropped = guarded ? candidates : [];|decision|D8b
LM5 an uncertain guard read as yes|packages/mindstone-core/src/memory/learning.ts|  const guarded = guard?.certain === true && guard.value === true;|  const guarded = guard?.value === true;|decision|D8c an uncertain guard changes nothing
LM6 an uncertain keep read as yes|packages/mindstone-core/src/memory/learning.ts|  const candidates = LEARNED_ASKED_KINDS.filter((kind) => answerOf(kind)?.certain && answerOf(kind)!.value === true);|  const candidates = LEARNED_ASKED_KINDS.filter((kind) => answerOf(kind)?.value === true);|decision|D8d
LM7 from_owner checked before none|packages/mindstone-core/src/memory/learning.ts|  if (candidates.length === 0 && uncertain.length === 0) return { outcome: "none",|  if (run.answers.from_owner?.certain && run.answers.from_owner.value !== true) return { outcome: "not_owner" };\n  if (candidates.length === 0 && uncertain.length === 0) return { outcome: "none",|decision|D8e every keep a certain no is none
LM8 from_owner not checked|packages/mindstone-core/src/memory/learning.ts|  if (!fromOwner?.certain) return { outcome: "uncertain", uncertain: ["from_owner"] };\n  if (fromOwner.value !== true) return { outcome: "not_owner" };|  void fromOwner;|decision|D8f
LM15 lasting_instruction gates a preference|packages/mindstone-core/src/memory/learning.ts|  const kept = candidates.filter((kind) => !dropped.includes(kind));|  const kept = candidates.filter((kind) => !dropped.includes(kind) && (kind !== "preference" {PIPE}{PIPE} (run.answers.lasting_instruction?.certain === true && run.answers.lasting_instruction.value === true)));|decision|D8g lasting_instruction gates nothing
LM16 uncertain wins over conversation_only|packages/mindstone-core/src/memory/learning.ts|  if (kept.length === 0) return dropped.length ? { outcome: "conversation_only", dropped } : { outcome: "uncertain", uncertain };|  if (kept.length === 0) return uncertain.length ? { outcome: "uncertain", uncertain } : { outcome: "conversation_only", dropped };|decision|D8h a dropped kind beside an uncertain one
LM14 only the first kind written|packages/mindstone-gateway/src/memory-learning.ts|    for (const record of records) {\n      if (record.outcome === "skipped_cap") continue;|    for (const record of records.slice(0, 1)) {\n      if (record.outcome === "skipped_cap") continue;|memory-learning|G16 a fact and a correction are both kept
LM17 the dropped kinds not recorded|packages/mindstone-gateway/src/memory-learning.ts|this.#record(turn, "conversation_only", { ...decisionCall, dropped: outcome.dropped, kind: outcome.dropped[0] });|this.#record(turn, "conversation_only", { ...decisionCall, kind: outcome.dropped[0] });|memory-learning|G4c a conversation-only correction keeps nothing
LM21 the writer cap removed|packages/mindstone-gateway/src/memory-learning.ts|outcome: i < LEARNING_MAX_KINDS_PER_TURN ? "not_run" : "skipped_cap"|outcome: "not_run"|memory-learning|G18 three kinds written
LM22 learning reads the raw message|packages/mindstone-gateway/src/memory-learning.ts|    const ownerWords = ownerWordsForDecision(turn.userEntry.text ?? "");|    const ownerWords = { ok: true, text: turn.userEntry.text ?? "" } as ReturnType<typeof ownerWordsForDecision>;|memory-learning|G17 a message of quotes only asks nothing
LM23 an unparsed file block read as typed words|packages/mindstone-gateway/src/owner-words.ts|  if (!quotable.ok) return { ok: false, reason: "file_context_unparsed" };|  if (!quotable.ok) return { ok: true, text: message };|memory-learning|U23 two file blocks
LM24 no typed words read as typed words|packages/mindstone-gateway/src/owner-words.ts|  return text ? { ok: true, text } : { ok: false, reason: "no_typed_words" };|  return { ok: true, text };|memory-learning|U22 a message of quotes only
LM25 the attachment notes kept|packages/mindstone-gateway/src/owner-words.ts|  const quotable = quotableOwnerText(message, { standIns: AGENT_SAVE_STAND_INS });|  const quotable = quotableOwnerText(message);|memory-learning|U24 the gateway's note for an attached image
LM27 the writer not told about someone else's words|packages/mindstone-core/src/memory/learning.ts|    `${NOT_SOMEONE_ELSES} Record nothing from it; if only someone else's words state it, answer with exactly NONE.`,\n||memory-learning|U1 the writer leaves someone else's words out
LM28 the loop goes on after a writer failure|packages/mindstone-gateway/src/memory-learning.ts|        record.writer = { model: writer, purpose: "memory_writer", durationMs: this.#now() - writerStarted, error: message };\n        break;|        record.writer = { model: writer, purpose: "memory_writer", durationMs: this.#now() - writerStarted, error: message };\n        continue;|memory-learning|U25 writer failure: the loop stops there
LM29 the loop goes on after a classification refusal|packages/mindstone-gateway/src/memory-learning.ts|          record.writer = { model: writer, reason: error instanceof Error ? error.message : "refused" };\n          break;|          record.writer = { model: writer, reason: error instanceof Error ? error.message : "refused" };\n          continue;|memory-learning|U25 classification refusal: the loop stops there
LM30 a writer failure hidden behind an empty note|packages/mindstone-gateway/src/memory-learning.ts|    const failedWriter = records.find((r) => r.outcome === "writer_failed");|    const failedWriter: KindRecord {PIPE} undefined = undefined;|memory-learning|U25 empty, then a writer failure: the loop stops there
LM32 a decision failure blamed on a writer|packages/mindstone-gateway/src/memory-learning.ts|    const pauseWho = outcome === "failed" ? "The decision model failed" :|    const pauseWho = (outcome as string) === "no outcome is this" ? "The decision model failed" :|memory-learning|U25 a decision failure's text names the decision model
LM33 the old top-level fields from the first kind, not the outcome's|packages/mindstone-gateway/src/memory-learning.ts|      const first = records.find((r) => r.outcome === "kept") ?? records.find((r) => r.outcome === top) ?? records[0]!;|      const first = records.find((r) => r.outcome === "kept") ?? records[0]!;|memory-learning|U25 empty, then a writer failure: the loop stops there
LM31 the refusing writer and its reason not at the top|packages/mindstone-gateway/src/memory-learning.ts|    const legacy: Record<string, unknown> = top === "skipped_classification" ?|    const legacy: Record<string, unknown> = (top as string) === "no outcome is this" ?|memory-learning|U25 classification refusal: the loop stops there
LM76 the measured tag on other weights told to set it again|packages/mindstone-core/src/memory/learning-support.ts|  if (ollamaTag(decision.model) === ollamaTag(tag)) {|  if (ollamaTag(decision.model) === "no tag is this") {|memory-learning|G19 the measured tag on other weights: the event names both digests and sets nothing
LM77 the fix suggests a pull|packages/mindstone-core/src/memory/learning-support.ts|(measured at digest ${measured12}; learning runs on it only when the server's ${tag} has that digest)|(measured; on the Ollama host: ollama pull ${tag})|memory-learning|G19 an unmeasured digest is asked nothing, and the event names the measured model
LM78 the event names the model already set as the one to set|packages/mindstone-gateway/src/memory-learning.ts|...(suggested && fix && !fix.sameTag ? { suggestedName:|...(suggested ? { suggestedName:|memory-learning|G19 the measured tag on other weights: the event names both digests and sets nothing
LM79 doctor tells the owner to set the model already set|packages/mindstone-core/src/doctor/doctor.ts|const fix = learning.decision ? learningUnsupportedFix(learning.decision, support)?.text :|const fix = learning.decision ? `set routing.backgroundDecisionModel to ${learning.decision.providerId}/${suggested}` :|memory-learning|G19 doctor, the measured tag on other weights
LM80 a refused --record empties the --log first|scripts/probe-decision.mjs|    if (tree.dirty) {\n      console.error("--record refused: this checkout has uncommitted changes|    if (tree.dirty) {\n      if (logFile) writeFileSync(logFile, "");\n      console.error("--record refused: this checkout has uncommitted changes|decision|D13e --record refuses a dirty tree before anything is asked
LM81 a --log already there is opened anyway|scripts/probe-decision.mjs|    if (there) {\n      console.error(`--log |    if (false) {\n      console.error(`--log |decision|D13e a --log already there is refused, its bytes as they were
LM82 a pass logged before its record is checked|scripts/probe-decision.mjs|    if (recorder) recorder.prepare(h, setFile);\n    console.log(`header ${JSON.stringify(h)}`);\n    log(h);|    console.log(`header ${JSON.stringify(h)}`);\n    log(h);\n    if (recorder) recorder.prepare(h, setFile);|decision|D13e --record into a folder holding the pass's record stops before anything is asked
LM83 a log points the runner at a set outside scripts/probe-sets|scripts/probe-decision.mjs|    if (!real {PIPE}{PIPE} !real.startsWith(`${setsDir}${sep}`)) refuse(|    if (!real) refuse(|decision|D13f a set the log names outside scripts/probe-sets is refused
LM84 a log over its cap is read whole|scripts/probe-decision.mjs|    if (stat.size > cap) throw new Error(|    if (false) throw new Error(|decision|D13f a log over its cap is refused by its size
LM85 a log line that isn't JSON is quoted|scripts/probe-decision.mjs|      } catch {\n        throw new Error(`line ${n + 1} of it isn't JSON`);|      } catch (error) {\n        throw error;|decision|D13f a log line that isn't JSON is refused by its number, without its text
LM86 a --set that isn't JSON is quoted|scripts/probe-decision.mjs|    throw new Error("not JSON");\n  }\n};|    throw new Error(`not JSON: ${bytes.toString("utf8").slice(0, 40)}`);\n  }\n};|decision|D13e a --set that isn't JSON is refused by name, without its content
LM87 --record runs outside a git tree|scripts/probe-decision.mjs|    if (tree.commit === null {PIPE}{PIPE} tree.dirty === null) {|    if (false) {|decision|D13e --record refuses a checkout that isn't a git tree, by that name, before anything is asked
LM88 --from-log calls a pass run outside git a dirty one|scripts/probe-decision.mjs|  for (const h of headers) if (h.commit === null {PIPE}{PIPE} h.dirty === null) refuse(|  for (const h of headers) if (false) refuse(|decision|D13f a pass run outside a git tree is refused by that name
LM89 an unread digest on the measured tag called another one|packages/mindstone-core/src/memory/learning-support.ts|    if (has === undefined) {|    if (has === "no digest is this") {|memory-learning|G19 the measured tag with its digest unread
LM90 the learned route gives no fix|packages/mindstone-gateway/src/memory-learning.ts|    ...(fix ? { fix } : {}),\n|  |memory-learning|G19 the learned route, the measured tag on other weights
LM91 the learned route gives a measured model a fix|packages/mindstone-gateway/src/memory-learning.ts|const fix = status && status.state !== "measured" && decision ?|const fix = status && decision ?|memory-learning|G19 the learned route, a measured digest has no fix
LM92 the learned route not told the decision model|packages/mindstone-gateway/src/index.ts|memoryLearning.lastSupport(settings.decision)?.at, settings.decision) }|memoryLearning.lastSupport(settings.decision)?.at) }|memory-learning|G19 the learned route, the measured tag on other weights
EOT

killed=0
survived=()
broken=()
while IFS='|' read -r name file find replace smoke row; do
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
  if [[ "${file}" == packages/* ]]; then
    built_mutant=1
    if ! build; then broken+=("${name} (does not build)"); tail -5 "${WORK}/build.log"; continue; fi
  fi
  if run_smoke "${smoke}"; then
    survived+=("${name}")
    echo "SURVIVED: ${name}"
  elif grep -qE "^FAIL .*${row}" "${WORK}/smoke.log"; then
    killed=$((killed + 1))
    echo "killed: ${name} by ${row} ($(grep -m1 -E "^FAIL .*${row}" "${WORK}/smoke.log" | cut -c1-160))"
  else
    broken+=("${name} (not killed by its row: $(grep -m1 -E '^FAIL|Error' "${WORK}/smoke.log" | cut -c1-160))")
  fi
done <<<"${MUTANTS}"
if anchors_only; then anchors_finish learning-decision "exactly once"; fi
reset_tree

if [[ ${#broken[@]} -gt 0 ]]; then printf 'BROKEN: %s\n' "${broken[@]}"; fi
if [[ ${#survived[@]} -gt 0 || ${#broken[@]} -gt 0 ]]; then
  echo "Learning decision mutation check failed: ${killed} killed, ${#survived[@]} survived, ${#broken[@]} broken."
  exit 1
fi
echo "Learning decision mutation check passed: all ${killed} mutants killed, each by its named row."

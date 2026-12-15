#!/usr/bin/env bash
# Mutation check for data classification PR 2 (#324): each guard the PR adds is turned off in a copy
# of the tree, the copy is built, and scripts/smoke-classification-preflight.sh or
# scripts/smoke-classification-config.sh must fail. A guard
# whose removal leaves the smoke green is reported and fails this check.
#   The six guards the PR is about: the refuse path, the route path, the sticky conversation level,
#   the rewind, ignoring a client-sent classification, the handoff session check. And the ones around
#   them: core's own refuse and route, the raise, the detectors, a required rewind, invalid config,
#   approval refusing, the context-window fit, the reset's permission and a connector's rotation.
# The working tree is never changed: mutants are built in a temporary copy that links node_modules
# and vendor. Binds base+75..80 (the preflight, config and ticketed smokes' ports), one mutant at a time. Takes a while.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-classification-mutation.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
cd "${PROJECT_ROOT}"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
echo "== Classification mutation check =="

# The copy: everything but node_modules, vendor and .git; node_modules entries are links to this
# tree's, except the workspace packages, which point at the copy's own.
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

run_smoke() {
  (cd "${WORK}/tree" && npm run build:mindstone >"${WORK}/build.log" 2>&1) || { echo "build failed:"; tail -20 "${WORK}/build.log"; return 2; }
  # Each smoke must pass, and a pass is its own last line, not only its exit code.
  (cd "${WORK}/tree" && SMOKE_SKIP_BUILD=1 ./scripts/smoke-classification-preflight.sh >"${WORK}/smoke.log" 2>&1) || return 1
  # A pass is each smoke's own last line, not only its exit code.
  grep -q "^Classification preflight smoke test passed.$" "${WORK}/smoke.log" || return 1
  (cd "${WORK}/tree" && SMOKE_SKIP_BUILD=1 ./scripts/smoke-classification-config.sh >>"${WORK}/smoke.log" 2>&1) || return 1
  grep -q "^Classification config section smoke test passed.$" "${WORK}/smoke.log" || return 1
  (cd "${WORK}/tree" && SMOKE_SKIP_BUILD=1 ./scripts/smoke-classification-ticketed.sh >>"${WORK}/smoke.log" 2>&1) || return 1
  grep -q "^Classification ticketed entry points smoke test passed.$" "${WORK}/smoke.log" || return 1
  (cd "${WORK}/tree" && ./scripts/smoke-classification-inventory.sh >>"${WORK}/smoke.log" 2>&1) || return 1
  grep -q "^Classification inventory passed.$" "${WORK}/smoke.log"
}

# The unmutated copy passes first, or nothing below means anything.
if ! anchors_only && ! run_smoke; then echo "the unmutated copy fails the smoke:"; tail -30 "${WORK}/smoke.log"; exit 1; fi
anchors_only || echo "unmutated copy: smoke passes"

# name | file | text to find (exactly once) | replacement
# (read, not $(cat <<EOF): bash 3.2 misparses a quote inside a heredoc in a command substitution.)
MUTANTS=""
IFS= read -r -d '' MUTANTS <<'EOF' || true
refuse path (gateway)|packages/mindstone-gateway/src/index.ts|  if (classified?.outcome.outcome === "refuse") {|  if (classified?.outcome.outcome === "refuse" && (false as boolean)) {
route path (gateway)|packages/mindstone-gateway/src/index.ts|  if (classified?.outcome.outcome === "route") model = { ...model, id: classified.outcome.model };|  if (classified?.outcome.outcome === "route" && (false as boolean)) model = { ...model, id: classified.outcome.model };
sticky level (the conversation level read back)|packages/mindstone-core/src/classification/turn.ts|    sessionLevel: sidecar ? sidecarLevel(policy, sidecar, rewind) : undefined,|    sessionLevel: undefined,
rewind lowers the level when it settles|packages/mindstone-gateway/src/index.ts|              lowerConversationLevelForRewind({ sessionKey: input.sessionKey, takenBack: hashes.takenBack, kept: hashes.kept, runId: raiseToken }, { paths: agentPaths });|              void hashes;
client-sent classification ignored|packages/mindstone-gateway/src/classification-gate.ts|  if (!classificationOn \|\| !metadata \|\| !Object.hasOwn(metadata, "classification")) return metadata;|  if (!classificationOn \|\| !metadata \|\| !Object.hasOwn(metadata, "classification") \|\| (true as boolean)) return metadata;
handoff session check (core chat turn)|packages/mindstone-core/src/chat/run.ts|    && handoffSessionKey(currentHandoff.text) === input.sessionKey|    && true
refuse path (core chat turn)|packages/mindstone-core/src/chat/run.ts|    if (classified.outcome.outcome === "refuse") {|    if (classified.outcome.outcome === "refuse" && (false as boolean)) {
route path (core chat turn)|packages/mindstone-core/src/chat/run.ts|  const turnModel: MindStoneModelInfo = classified?.outcome.outcome === "route" ? { ...input.model, id: classified.outcome.model } : input.model;|  const turnModel: MindStoneModelInfo = input.model;
the conversation level is raised|packages/mindstone-core/src/classification/turn.ts|  if (outcome.outcome !== "refuse") {|  if (outcome.outcome !== "refuse" && (false as boolean)) {
detectors raise a label|packages/mindstone-core/src/classification/ledger.ts|  const detected = detectedLevel(policy, hits);|  const detected = undefined as string \| undefined;
a required rewind that doesn't happen stops the turn|packages/mindstone-gateway/src/pi-session-executor.ts|?.mustRewind === true && !rewind.rewound) throw new PiSessionRewindRequiredError();|?.mustRewind === true && false) throw new PiSessionRewindRequiredError();
an invalid enabled config refuses|packages/mindstone-core/src/classification/ledger.ts|  if (loaded.invalid) {|  if (loaded.invalid && (false as boolean)) {
approval refuses until PR 10, and says so|packages/mindstone-core/src/classification/ledger.ts|  if (decision.outcome === "approval") return refusal("approval_pending");|  if (decision.outcome === "approval") return refusal("uncleared");
a route target must fit the conversation|packages/mindstone-core/src/classification/ledger.ts|      if (input.fits && !(await input.fits(candidate))) continue;|      void input.fits;
a reset needs advanced settings|packages/mindstone-gateway/src/index.ts|    if (!readAdminPermissions(paths.dataDir).advancedSettings) {\n      refuse(403, { error: "resetting a conversation's classification level|    if ((false as boolean) && !readAdminPermissions(paths.dataDir).advancedSettings) {\n      refuse(403, { error: "resetting a conversation's classification level
concurrent turns on a conversation decide one at a time|packages/mindstone-core/src/classification/turn.ts|  await previous;\n  try {|  void previous;\n  try {
a route target Pi's registry doesn't list never fits|packages/mindstone-gateway/src/classification-gate.ts|  if (!listed) return false;|  if (!listed) return true;
the last check on the model Pi resolved (pi-session)|packages/mindstone-gateway/src/pi-session-executor.ts|      if (typeof classificationCheck === "function") (classificationCheck|      if (typeof classificationCheck === "function" && (false as boolean)) (classificationCheck
the last check counts a level risen since preflight|packages/mindstone-core/src/classification/turn.ts|      if (now) levels.push(now.level);|      void now;
a turn records only what it adds|packages/mindstone-core/src/classification/turn.ts|      level: classified.ledger.added.level,|      level: classified.ledger.level,
a late refusal drops the turn's raise|packages/mindstone-gateway/src/index.ts|        dropConversationRaise({ sessionKey: input.sessionKey, runId: raiseToken }, { paths: agentPaths });|        void raiseToken;
a refused turn doesn't move the conversation path|packages/mindstone-gateway/src/index.ts|    if (!turnNotAsked(routed.body)) recordConversationPath(|    if (true as boolean) recordConversationPath(
the last check on the model Pi resolved (pi route)|packages/mindstone-gateway/src/pi-provider.ts|    if (typeof classificationCheck === "function") (classificationCheck|    if (typeof classificationCheck === "function" && (false as boolean)) (classificationCheck
a handoff is recorded at the level of its whole tail|packages/mindstone-core/src/classification/ledger.ts|  return maxLevel(policy.order, entries.filter((entry) => entry.role !== "event").map((entry) => ledgerEntryLabel(policy, entry).level), turnLevel);|  return maxLevel(policy.order, [], turnLevel);
an unreadable raise makes the sidecar unreadable|packages/mindstone-core/src/classification/sidecar.ts|    if (raises.length !== parsed.raises.length) return undefined;|    void raises;
entries stored while the config is invalid are labelled at the top|packages/mindstone-core/src/classification/ledger.ts|  else loaded = askedOn ? Object.freeze({ policy: INVALID_LABEL_POLICY,|  else loaded = askedOn ? Object.freeze({ policy: OFF_POLICY,
a stopped reply is labelled at its turn's level|packages/mindstone-gateway/src/index.ts|          decidedTurn = decided;|          void decided;
the invalid-config notice tells the user an admin must fix the settings|packages/mindstone-core/src/classification/ledger.ts|no message is sent to any model until an admin fixes the classification settings|no message is sent to any model for now
a reset connector conversation uses its fresh session|packages/mindstone-gateway/src/index.ts|  const sessionKey = connectorClassification.enabled ? rotatedSessionKey(baseSessionKey, { paths: store.paths }) : baseSessionKey;|  const sessionKey = baseSessionKey;
classification is an editable config section|packages/mindstone-gateway/src/admin-api.ts|  "classification",\n  "contextManagement",|  "contextManagement",
a classification block that doesn't validate can't be turned on|packages/mindstone-gateway/src/index.ts|        if (!resolved.ok && turnsOn) {|        if (!resolved.ok && turnsOn && (false as boolean)) {
classification's permission is checked before validation|packages/mindstone-gateway/src/index.ts|        if (!readAdminPermissions(paths.dataDir).advancedSettings) {\n          refuse(403, {\n            error: "these settings need the advanced-settings permission",\n            errors: changed.map(|        if ((false as boolean) && !readAdminPermissions(paths.dataDir).advancedSettings) {\n          refuse(403, {\n            error: "these settings need the advanced-settings permission",\n            errors: changed.map(
classification problems don't quote the value|packages/mindstone-gateway/src/index.ts|  return maskInlineSecrets(issue.replace(/([,;] got )|  return maskInlineSecrets(issue.replace(/(DISABLED)
the credential detector isn't masked as a secret|packages/mindstone-gateway/src/admin-api.ts|  if (isDetectorSettings(key, value)) return false;|  void isDetectorSettings;
the credential detector can be written|packages/mindstone-gateway/src/admin-api.ts|  const secretSlot = !detectorSlot && (|  const secretSlot = (detectorSlot \|\| true) && (
classification warnings are returned|packages/mindstone-gateway/src/index.ts|      const warnings = [...classificationWarnings, ...teamsWarnings, ...storedIdNote];|      const warnings = [...teamsWarnings, ...storedIdNote];
the guarded runtime checks completeSimple|packages/mindstone-gateway/src/classification-runtime.ts|          try {\n            checkClassifiedModelCall(modelId(model));\n          } catch (error) {\n            return Promise.reject(error);|          try {\n            void modelId;\n          } catch (error) {\n            return Promise.reject(error);
the guarded runtime checks streamSimple|packages/mindstone-gateway/src/classification-runtime.ts|          try {\n            checkClassifiedModelCall(modelId(model));\n          } catch (error) {\n            if (error instanceof ClassificationCallRefusedError)|          try {\n            void modelId;\n          } catch (error) {\n            if (error instanceof ClassificationCallRefusedError)
a forged ticket is refused at runtime|packages/mindstone-core/src/classification/scope.ts|    if (!check.ok) refuse(|    if (!check.ok && (false as boolean)) refuse(
a call after the turn ended is refused|packages/mindstone-core/src/classification/scope.ts|  if (scope!.closed) refuse(|  if (scope!.closed && (false as boolean)) refuse(
a call outside any scope is refused when on|packages/mindstone-core/src/classification/scope.ts|  if (!scope) refuse({ model, level: policy.order.top, reasons: [], why: "no_scope" });|  if (!scope) return;
the payload backstop stops the request|packages/mindstone-gateway/src/pi-session-executor.ts|    if (refused) throw new Error(|    if (refused && (false as boolean)) throw new Error(
the turn's calls run in its classification scope|packages/mindstone-gateway/src/index.ts|  const inCallScope = <T,>(fn: () => T): T => (callScope ? withClassificationScope(callScope, fn) : fn());|  const inCallScope = <T,>(fn: () => T): T => fn();
a mid-turn refusal becomes a notice and raises the conversation|packages/mindstone-gateway/src/index.ts|    if (classified && callScope?.refused && isClassificationRefusal(error) && !(error instanceof PiSessionRewindRequiredError)|    if ((false as boolean) && classified && callScope?.refused && isClassificationRefusal(error) && !(error instanceof PiSessionRewindRequiredError)
a title written without a model masks what the detectors find|packages/mindstone-gateway/src/classification-gate.ts|  const masked = maskDetectorHits(firstLine, detectClassified(firstLine, policyDetectorOptions(policy)));|  const masked = firstLine;
a summary no model is cleared for is refused|packages/mindstone-gateway/src/index.ts|      if (summaryClassification?.outcome.outcome === "refuse") {|      if (summaryClassification?.outcome.outcome === "refuse" && (false as boolean)) {
old messages under a fresh conversation id keep their level|packages/mindstone-gateway/src/classification-gate.ts|  if (indexed) labels.push({ level: indexed, by: "inherited" });|  void indexed;
the vision model's refusal is the image's note|packages/mindstone-gateway/src/turn-images.ts|      if (error instanceof ClassificationCallRefusedError) {|      if (error instanceof ClassificationCallRefusedError && (false as boolean)) {
no discovered extensions or context files when on|packages/mindstone-gateway/src/index.ts|  if (classificationPolicyFor(config).enabled) {\n    options.noDiscoveredExtensions = true;|  if ((false as boolean) && classificationPolicyFor(config).enabled) {\n    options.noDiscoveredExtensions = true;
learning above clearance is skipped|packages/mindstone-gateway/src/memory-learning.ts|    if (turn.classification?.skip) {|    if (turn.classification?.skip && (false as boolean)) {
CLI chat's route target must fit|packages/mindstone-core/src/chat/run.ts|      fits: (candidate) => routeTargetFitsProvider(input.provider, candidate, entries, reservedPromptTokens(input.metadata)),|      fits: undefined,
the decision model is checked like any model|packages/mindstone-gateway/src/decision-model.ts|    checkClassifiedModelCall(input.target.name);|    void input.target.name;
the route note is stripped before a model reads it|packages/mindstone-core/src/channels/gateway-notes.ts|  if (CLASSIFICATION_ROUTE_NOTE.test(text)) return true;|  void CLASSIFICATION_ROUTE_NOTE;
a refusal after earlier text still ends the turn as refused|packages/mindstone-gateway/src/pi-session-executor.ts|        if (stoppedByClassification?.includes(CLASSIFICATION_REFUSAL_MARKER)) throw|        if ((false as boolean) && stoppedByClassification?.includes(CLASSIFICATION_REFUSAL_MARKER)) throw
the runtime's other model methods are guarded|packages/mindstone-gateway/src/classification-runtime.ts|const PROMISE_METHODS = new Set(["completeSimple", "complete", "fetchDeferred"]);|const PROMISE_METHODS = new Set(["completeSimple", "fetchDeferred"]);
a turn is reported refused only when its failure is the refusal|packages/mindstone-core/src/chat/run.ts|    if (classified && callScope?.refused && isClassificationRefusal(error) &&|    if (classified && callScope?.refused &&
a refused background call is a skip, not a failure|packages/mindstone-gateway/src/memory-learning.ts|      if (isClassificationRefusal(error)) {\n        this.#record(turn, "skipped_classification", { model: decisionModel,|      if ((false as boolean) && isClassificationRefusal(error)) {\n        this.#record(turn, "skipped_classification", { model: decisionModel,
the provider's runtime is guarded|packages/mindstone-gateway/src/pi-provider.ts|    const runtime = guardModelRuntime(await modules.ModelRuntime.create(|    const runtime = (await modules.ModelRuntime.create(
EOF

killed=0
survived=()
total=0
while IFS= read -r line; do
  [[ -z "${line}" ]] && continue
  total=$((total + 1))
  name="${line%%|*}"; rest="${line#*|}"
  file="${rest%%|*}"; rest="${rest#*|}"
  # Split on the first unescaped "|": the find text and the replacement may hold "\|".
  find_text="$(python3 -c 'import re,sys; parts=re.split(r"(?<!\\)\|", sys.argv[1], maxsplit=1); print(parts[0].replace("\\|","|").replace("\\n","\n"), end="")' "${rest}")"
  replace_text="$(python3 -c 'import re,sys; parts=re.split(r"(?<!\\)\|", sys.argv[1], maxsplit=1); print(parts[1].replace("\\|","|").replace("\\n","\n"), end="")' "${rest}")"
  if anchors_only; then anchors_edit "${WORK}/tree/${file}" "${find_text}" "${replace_text}"; anchors_mutant "${name}"; continue; fi
  cp "${WORK}/tree/${file}" "${WORK}/original"
  FIND="${find_text}" REPLACE="${replace_text}" python3 - "${WORK}/tree/${file}" <<'PY'
import os, sys
path = sys.argv[1]
text = open(path).read()
find, replace = os.environ["FIND"], os.environ["REPLACE"]
if text.count(find) != 1:
    sys.exit(f"the mutant's text is found {text.count(find)} times in {path}: {find[:80]!r}")
open(path, "w").write(text.replace(find, replace))
PY
  if run_smoke; then
    echo "SURVIVED: ${name}"
    survived+=("${name}")
  else
    status=$?
    if [[ "${status}" -eq 2 ]]; then echo "BUILD FAILED: ${name}"; cp "${WORK}/original" "${WORK}/tree/${file}"; exit 1; fi
    failed_at="$(grep -E '^FAIL|AssertionError|Error \[ERR_ASSERTION\]|^  message:|^[a-z].*!= |^packages/.*(allowed|missing|gone)' "${WORK}/smoke.log" | head -1 | cut -c1-160 || true)"
    echo "killed: ${name} (${failed_at:-smoke failed})"
    killed=$((killed + 1))
  fi
  cp "${WORK}/original" "${WORK}/tree/${file}"
done <<<"${MUTANTS}"
if anchors_only; then anchors_finish classification "exactly once"; fi

if [[ "${total}" -lt 58 ]]; then echo "only ${total} mutants were read; expected 58"; exit 1; fi
echo "${killed} of ${total} mutants killed"
if [[ ${#survived[@]} -gt 0 ]]; then
  printf 'survived: %s\n' "${survived[@]}"
  exit 1
fi
echo "Classification mutation check passed."
